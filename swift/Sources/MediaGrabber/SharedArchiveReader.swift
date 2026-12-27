import Darwin
import Foundation
import MediaGrabberSQLite

/// Compatibility access to the indexed fallback archive. Reads never upgrade
/// it; an explicit relink can update one independently verified location.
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
        var attemptID: UUID? = nil
        var outputSet: [Location]? = nil
        var outputFolderRelink: TransferJournal.Record.OutputFolderRelink? = nil

        func checkOutputSet(volumeAt: @escaping @Sendable (URL) -> UUID?) -> TransferJournal.CheckedFiles? {
            guard let outputSet, let first = outputSet.first else { return nil }
            let original = TransferJournal.Record.OutputFolderRelink(
                directory: URL(fileURLWithPath: first.path).deletingLastPathComponent().path, volumeID: first.volume)
            let linked = outputFolderRelink.map { Self.checkOutputFolder(outputSet, at: $0, volumeAt: volumeAt) }
            if let linked, linked.status == .verified { return linked }
            let checked = Self.checkOutputFolder(outputSet, at: original, volumeAt: volumeAt)
            if checked.status == .verified || linked == nil { return checked }
            let status: TransferDestination.ArchiveEvidence =
                checked.status == .unavailable || linked?.status == .unavailable ? .unavailable :
                (checked.status == .missing && linked?.status == .missing ? .missing : .unverified)
            return .init(status: status, verifiedURLs: [])
        }

        static func checkOutputFolder(_ files: [Location], at link: TransferJournal.Record.OutputFolderRelink,
                                      volumeAt: @escaping @Sendable (URL) -> UUID?) -> TransferJournal.CheckedFiles {
            let folder = URL(fileURLWithPath: link.directory, isDirectory: true)
            let evidence = files.map {
                TransferDestination.FileEvidence(path: folder.appendingPathComponent(URL(fileURLWithPath: $0.path).lastPathComponent).path,
                                                 size: $0.file.size, sha256: $0.file.sha256)
            }
            let paths = evidence.map(\.path)
            let status = TransferDestination.recheckArchive(directory: link.directory, volumeID: link.volumeID,
                files: paths, evidence: evidence, volumeAt: volumeAt)
            return .init(status: status, verifiedURLs: status == .verified ? paths.map { URL(fileURLWithPath: $0) } : [])
        }
    }

    struct HistoryEntry: Equatable, Identifiable, Sendable {
        let id: UUID
        let completed: Date
        let path: String
        let title: String?
        let candidate: Candidate
        var legacy = false
        var fallbackJobID: UUID? = nil

        func check(volumeAt: @escaping @Sendable (URL) -> UUID?) -> TransferJournal.CheckedFiles {
            if let checked = candidate.checkOutputSet(volumeAt: volumeAt) { return checked }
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

        func admission(force: Bool, excluding attemptIDs: Set<UUID> = [],
                       volumeAt: @escaping @Sendable (URL) -> UUID?) -> TransferJournal.Admission {
            let eligible = candidates.filter { candidate in
                candidate.attemptID.map { !attemptIDs.contains($0) } ?? true
            }
            guard !eligible.isEmpty else { return truncated ? .needsVerification : .new }
            var unknown = truncated
            var offline = false
            for candidate in eligible {
                if Task.isCancelled { return .needsVerification }
                if let checked = candidate.checkOutputSet(volumeAt: volumeAt) {
                    switch checked.status {
                    case .verified: return force ? .forced : .existing
                    case .missing: break
                    case .unavailable: offline = true
                    case .unverified: unknown = true
                    }
                    continue
                }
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

    enum Failure: Error { case unavailable, openFailed(Int32) }
    let database: URL
    private let openDatabase: @Sendable (String, UnsafeMutablePointer<OpaquePointer?>, Int32) -> Int32

    init(database: URL, openDatabase: @escaping @Sendable (String, UnsafeMutablePointer<OpaquePointer?>, Int32) -> Int32 = {
        sqlite3_open_v2($0, $1, $2, nil)
    }) {
        self.database = database
        self.openDatabase = openDatabase
    }

    func snapshot(_ key: String) throws -> Snapshot {
        let empty = Snapshot(candidates: [], truncated: false)
        return try withSnapshot(default: empty) { connection, tables in
            guard tables.contains("archive_candidates_v1") else { return empty }
            let (columns, joins, manifest) = Self.locations(tables)
            let sql = """
                SELECT c.path,\(columns),c.attempt_id,\(manifest)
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
                    candidates.append(Self.candidate(statement, attemptIndex: 8, manifestIndex: 9))
                default: throw Failure.unavailable
                }
            }
        }
    }

    /// One consistent, indexed lookup for a reviewed playlist. SQLite work is
    /// batched below the parameter limit and does not probe media files.
    func snapshots(_ keys: Set<String>) throws -> [String: Snapshot] {
        guard !keys.isEmpty else { return [:] }
        return try withSnapshot(default: [:]) { connection, tables in
            guard tables.contains("archive_candidates_v1") else { return [:] }
            let (columns, joins, manifest) = Self.locations(tables)
            let sorted = keys.sorted()
            var result: [String: Snapshot] = [:]
            for start in stride(from: 0, to: sorted.count, by: 200) {
                try Task.checkCancellation()
                let chunk = sorted[start..<min(start + 200, sorted.count)]
                let parameters = Array(repeating: "(?)", count: chunk.count).joined(separator: ",")
                let statement = try Self.prepare(connection, """
                    WITH selected(key) AS (VALUES \(parameters)), latest(id) AS (
                        SELECT c.rowid FROM selected s JOIN archive_candidates_v1 c ON c.rowid IN (
                            SELECT a.rowid FROM archive_candidates_v1 a
                            WHERE a.media_identity = s.key ORDER BY a.rowid DESC LIMIT 5
                        )
                    )
                    SELECT c.path,\(columns),c.media_identity,c.attempt_id,\(manifest)
                    FROM latest l JOIN archive_candidates_v1 c ON c.rowid = l.id \(joins)
                    ORDER BY c.rowid DESC
                    """)
                defer { sqlite3_finalize(statement) }
                for (offset, key) in chunk.enumerated() { try Self.bind(statement, key, at: Int32(offset + 1)) }
                var candidates: [String: [Candidate]] = [:]
                while true {
                    try Task.checkCancellation()
                    let step = sqlite3_step(statement)
                    if step == SQLITE_DONE { break }
                    guard step == SQLITE_ROW, let key = Self.text(statement, 8, limit: 64) else { throw Failure.unavailable }
                    candidates[key, default: []].append(Self.candidate(statement, attemptIndex: 9, manifestIndex: 10))
                }
                for (key, rows) in candidates {
                    result[key] = Snapshot(candidates: Array(rows.prefix(4)), truncated: rows.count > 4)
                }
            }
            return result
        }
    }

    struct RecentHistory: Sendable {
        var entries: [HistoryEntry] = []
        var limited = false
    }

    func recentHistory() throws -> RecentHistory {
        try withSnapshot(default: RecentHistory()) { connection, tables in
            var archived = try Self.history(id: nil, connection: connection, tables: tables)
            guard tables.contains("jobs"),
                  try Self.hasJobColumns(connection, requiring: ["id", "status", "title", "output_file", "updated_at"]) else {
                return archived
            }
            let legacy = try Self.legacyHistory(connection)
            let archivedJobs = Set(archived.entries.compactMap(\.fallbackJobID))
            archived.entries += legacy.entries.filter { !archivedJobs.contains($0.id) }
            archived.limited = archived.limited || legacy.limited || archived.entries.count > 500
            archived.entries.sort {
                $0.completed == $1.completed ? $0.id.uuidString < $1.id.uuidString : $0.completed > $1.completed
            }
            if archived.entries.count > 500 { archived.entries = Array(archived.entries.prefix(500)) }
            return archived
        }
    }

    private static func hasJobColumns(_ connection: OpaquePointer, requiring columns: Set<String>) throws -> Bool {
        let statement = try prepare(connection, "PRAGMA table_info(jobs)")
        defer { sqlite3_finalize(statement) }
        var required = columns
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return required.isEmpty
            case SQLITE_ROW:
                if let name = text(statement, 1, limit: 64) { required.remove(name) }
            default: throw Failure.unavailable
            }
        }
    }

    private static func legacyHistory(_ connection: OpaquePointer) throws -> RecentHistory {
        let statement = try prepare(connection, """
            SELECT output_file,NULL,NULL,NULL,NULL,NULL,NULL,NULL,id,updated_at,title,id,NULL,NULL,NULL
            FROM jobs WHERE status IN ('Completed','Completed with warnings') AND output_file != ''
            ORDER BY updated_at DESC,id LIMIT 501
            """)
        defer { sqlite3_finalize(statement) }
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        var result = RecentHistory()
        var rows = 0
        while true {
            try Task.checkCancellation()
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return result
            case SQLITE_ROW:
                rows += 1
                if rows > 500 { result.limited = true; return result }
                if var entry = historyEntry(statement, precise: precise, standard: standard) {
                    entry.legacy = true
                    result.entries.append(entry)
                }
            default: throw Failure.unavailable
            }
        }
    }

    func relinkOutputFolder(_ entry: HistoryEntry, to selected: URL,
                            volumeAt: @escaping @Sendable (URL) -> UUID?) throws {
        guard let files = entry.candidate.outputSet, try historyEntry(entry.id) == entry else {
            throw TransferJournal.Failure.invalidTransition
        }
        guard selected.isFileURL, selected.host == nil || selected.host == "" || selected.host == "localhost",
              !selected.path.utf8.contains(0) else { throw TransferJournal.Failure.relinkNotVerified }
        let folder = selected.resolvingSymlinksInPath()
        guard folder.path.utf8.count <= 4096, let volume = volumeAt(folder) else {
            throw TransferJournal.Failure.relinkNotVerified
        }
        let replacement = TransferJournal.Record.OutputFolderRelink(directory: folder.path, volumeID: volume)
        let paths = files.map { folder.appendingPathComponent(URL(fileURLWithPath: $0.path).lastPathComponent).path }
        func stamps() throws -> [stat] {
            try paths.map { path in
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                    throw TransferJournal.Failure.relinkNotVerified
                }
                return info
            }
        }
        let verified = try stamps()
        guard Candidate.checkOutputFolder(files, at: replacement, volumeAt: volumeAt).status == .verified else {
            throw TransferJournal.Failure.relinkNotVerified
        }
        try Task.checkCancellation()
        try withSnapshot(default: (), writing: true) { connection, tables in
            guard try Self.history(id: entry.id, connection: connection, tables: tables).entries.first == entry else {
                throw TransferJournal.Failure.invalidTransition
            }
            let create = """
                CREATE TABLE IF NOT EXISTS archive_output_relinks_v1 (
                    attempt_id TEXT PRIMARY KEY NOT NULL, directory TEXT NOT NULL, volume_id TEXT NOT NULL)
                """
            guard sqlite3_exec(connection, create, nil, nil, nil) == SQLITE_OK else { throw Failure.unavailable }
            let statement = try Self.prepare(connection, """
                INSERT INTO archive_output_relinks_v1(attempt_id,directory,volume_id)
                SELECT attempt_id,?,? FROM archive_output_sets_v1 WHERE attempt_id IN (?,?)
                ON CONFLICT(attempt_id) DO UPDATE SET directory=excluded.directory, volume_id=excluded.volume_id
                """)
            defer { sqlite3_finalize(statement) }
            try Self.bind(statement, folder.path, at: 1)
            try Self.bind(statement, volume.uuidString, at: 2)
            try Self.bind(statement, entry.id.uuidString, at: 3)
            try Self.bind(statement, entry.id.uuidString.lowercased(), at: 4)
            try Task.checkCancellation()
            guard try zip(verified, stamps()).allSatisfy({ TransferDestination.sameFile($0.0, $0.1) }),
                  sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(connection) == 1,
                  sqlite3_exec(connection, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw Failure.unavailable }
        }
    }

    func historyEntry(_ id: UUID) throws -> HistoryEntry? { try history(id: id).entries.first }

    private func history(id: UUID?) throws -> RecentHistory {
        try withSnapshot(default: RecentHistory()) { connection, tables in
            try Self.history(id: id, connection: connection, tables: tables)
        }
    }

    private static func history(id: UUID?, connection: OpaquePointer, tables: Set<String>) throws -> RecentHistory {
        guard tables.contains("archive_candidates_v1") else { return RecentHistory() }
        let (columns, joins, manifest) = Self.locations(tables)
        let hasJobs = try tables.contains("jobs") && Self.hasJobColumns(connection, requiring: ["id", "title"])
        let title = hasJobs ? "j.title" : "NULL"
        let jobJoin = hasJobs ? "LEFT JOIN jobs j ON j.id = c.job_id" : ""
        let restriction = id == nil ? "ORDER BY c.rowid DESC LIMIT 501" : "WHERE c.attempt_id IN (?, ?) LIMIT 2"
        let statement = try Self.prepare(connection, """
            SELECT c.path,\(columns),c.attempt_id,c.completed_at,\(title),c.job_id,\(manifest)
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

    /// Verify outside SQLite's writer lock, then compare and update the exact
    /// displayed row inside one transaction. A stale picker cannot undo a relink.
    func relink(_ entry: HistoryEntry, to selected: URL,
                volumeAt: @escaping @Sendable (URL) -> UUID?) throws {
        guard let original = entry.candidate.original, try historyEntry(entry.id) == entry else {
            throw TransferJournal.Failure.invalidTransition
        }
        guard selected.isFileURL, !selected.path.utf8.contains(0) else {
            throw TransferJournal.Failure.relinkNotVerified
        }
        let folder = selected.deletingLastPathComponent().resolvingSymlinksInPath()
        let target = folder.appendingPathComponent(selected.lastPathComponent)
        var before = stat(), after = stat()
        guard Self.validPath(target.path), lstat(target.path, &before) == 0,
              let (volume, evidence) = TransferDestination.verifyRelink(selected, expected: original.file, volumeAt: volumeAt),
              evidence.path == target.path, lstat(target.path, &after) == 0,
              TransferDestination.sameFile(before, after),
              let mtime = Self.nanoseconds(after.st_mtimespec), let ctime = Self.nanoseconds(after.st_ctimespec) else {
            throw TransferJournal.Failure.relinkNotVerified
        }
        try Task.checkCancellation()
        try withSnapshot(default: (), writing: true) { connection, tables in
            guard tables.contains("archive_relinks_v1"),
                  try Self.history(id: entry.id, connection: connection, tables: tables).entries.first == entry else {
                throw TransferJournal.Failure.invalidTransition
            }
            let statement = try Self.prepare(connection, """
                INSERT INTO archive_relinks_v1(attempt_id,path,volume_id,device,inode,size,modified_ns,changed_ns,sha256)
                SELECT attempt_id,?,?,?,?,?,?,?,? FROM archive_candidates_v1 WHERE attempt_id IN (?,?)
                ON CONFLICT(attempt_id) DO UPDATE SET path=excluded.path,volume_id=excluded.volume_id,
                    device=excluded.device,inode=excluded.inode,size=excluded.size,modified_ns=excluded.modified_ns,
                    changed_ns=excluded.changed_ns,sha256=excluded.sha256
                """)
            defer { sqlite3_finalize(statement) }
            try Self.bind(statement, evidence.path, at: 1)
            try Self.bind(statement, volume.uuidString, at: 2)
            try Self.bind(statement, String(after.st_ino), at: 4)
            try Self.bind(statement, evidence.sha256, at: 8)
            try Self.bind(statement, entry.id.uuidString, at: 9)
            try Self.bind(statement, entry.id.uuidString.lowercased(), at: 10)
            try Task.checkCancellation()
            var latest = stat()
            guard lstat(target.path, &latest) == 0, TransferDestination.sameFile(after, latest),
                  sqlite3_bind_int64(statement, 3, Int64(after.st_dev)) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 5, evidence.size) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 6, mtime) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 7, ctime) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(connection) == 1,
                  sqlite3_exec(connection, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw Failure.unavailable }
        }
    }

    private static func nanoseconds(_ time: timespec) -> Int64? {
        let (seconds, overflow) = Int64(time.tv_sec).multipliedReportingOverflow(by: 1_000_000_000)
        let (total, extra) = seconds.addingReportingOverflow(Int64(time.tv_nsec))
        return overflow || extra ? nil : total
    }

    private func withSnapshot<Value>(default empty: Value, writing: Bool = false,
                                     _ read: (OpaquePointer, Set<String>) throws -> Value) throws -> Value {
        // macOS can expose a legitimate database through an aliased parent
        // (e.g. /var or /tmp). Resolve only the parent so SQLite's no-follow
        // check still rejects a symlink at the database leaf.
        let parent = database.deletingLastPathComponent().resolvingSymlinksInPath()
        let path = parent.appendingPathComponent(database.lastPathComponent).path
        var info = stat()
        if lstat(path, &info) != 0 {
            if errno == ENOENT, !writing { return empty }
            throw Failure.unavailable
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw Failure.unavailable }
        func unchangedRegularFile() -> Bool {
            var current = stat()
            return lstat(path, &current) == 0 && current.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
                && info.st_dev == current.st_dev && info.st_ino == current.st_ino
        }
        var connection: OpaquePointer?
        let access = writing ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
        var opened = openDatabase(path, &connection, access | SQLITE_OPEN_NOFOLLOW)
        defer { if let connection { sqlite3_close(connection) } }
        // Hosted macOS also returns plain CANTOPEN for a canonical regular
        // file with NOFOLLOW. Retry only that result, without CREATE, and
        // refuse an observed replacement or leaf symlink before using SQL.
        if opened == SQLITE_CANTOPEN && unchangedRegularFile() {
            if let connection { sqlite3_close(connection) }
            connection = nil
            opened = openDatabase(path, &connection, access)
        }
        guard opened == SQLITE_OK, let connection else { throw Failure.openFailed(opened) }
        guard unchangedRegularFile() else { throw Failure.unavailable }
        sqlite3_busy_timeout(connection, 200)
        // Read schema and rows in one consistent WAL snapshot, including when
        // the fallback upgrades an older database concurrently.
        let setup = writing ? "PRAGMA trusted_schema=OFF; BEGIN IMMEDIATE" : "PRAGMA trusted_schema=OFF; BEGIN"
        guard sqlite3_exec(connection, setup, nil, nil, nil) == SQLITE_OK else {
            throw Failure.unavailable
        }
        return try read(connection, tableNames(connection))
    }

    private static func locations(_ tables: Set<String>) -> (String, String, String) {
        let baselines = tables.contains("archive_file_baselines_v1")
        let relinks = baselines && tables.contains("archive_relinks_v1")
        let originals = baselines ? "b.volume_id,b.size,b.sha256" : "NULL,NULL,NULL"
        let replacements = relinks ? "r.path,r.volume_id,r.size,r.sha256" : "NULL,NULL,NULL,NULL"
        let baselineJoin = baselines ? "LEFT JOIN archive_file_baselines_v1 b USING(attempt_id)" : ""
        let relinkJoin = relinks ? "LEFT JOIN archive_relinks_v1 r USING(attempt_id)" : ""
        let sets = tables.contains("archive_output_sets_v1")
        let setJoin = sets ? "LEFT JOIN archive_output_sets_v1 m USING(attempt_id)" : ""
        let folderLinks = sets && tables.contains("archive_output_relinks_v1")
        let folderJoin = folderLinks ? "LEFT JOIN archive_output_relinks_v1 s USING(attempt_id)" : ""
        let manifest = sets ? "m.files" : "NULL"
        return ("\(originals),\(replacements)", "\(baselineJoin) \(relinkJoin) \(setJoin) \(folderJoin)",
                manifest + (folderLinks ? ",s.directory,s.volume_id" : ",NULL,NULL"))
    }

    private static func bind(_ statement: OpaquePointer, _ value: String, at index: Int32 = 1) throws {
        let result = value.withCString {
            sqlite3_bind_text(statement, index, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        guard result == SQLITE_OK else { throw Failure.unavailable }
    }

    private static func candidate(_ row: OpaquePointer, attemptIndex: Int32, manifestIndex: Int32) -> Candidate {
        let attempt = text(row, attemptIndex, limit: 36).flatMap { UUID(uuidString: $0) }
        if sqlite3_column_type(row, manifestIndex) != SQLITE_NULL {
            let manifest = text(row, manifestIndex, limit: 100_000)
            let primary = text(row, 0, limit: 4096)
            let files = outputSet(manifest, primary: primary)
            var folderLink: TransferJournal.Record.OutputFolderRelink?
            if files != nil, let directory = text(row, manifestIndex + 1, limit: 4096), directory.hasPrefix("/"),
               URL(fileURLWithPath: directory).standardizedFileURL.path == directory,
               let id = text(row, manifestIndex + 2, limit: 36), let volume = UUID(uuidString: id) {
                folderLink = .init(directory: directory, volumeID: volume)
            }
            return Candidate(original: nil, relink: nil, attemptID: attempt, outputSet: files, outputFolderRelink: folderLink)
        }
        let original = location(row, at: 0)
        let link = location(row, at: 4)
        let relink = original?.file.size == link?.file.size && original?.file.sha256 == link?.file.sha256 ? link : nil
        return Candidate(original: original, relink: relink, attemptID: attempt)
    }

    private struct ManifestFile: Decodable {
        let path: String
        let volume: UUID
        let size: Int64
        let sha256: String
    }

    private static func outputSet(_ manifest: String?, primary: String?) -> [Location]? {
        guard let manifest, let primary, validPath(primary),
              let files = try? JSONDecoder().decode([ManifestFile].self, from: Data(manifest.utf8)),
              (2...16).contains(files.count), let volume = files.first?.volume else { return nil }
        let parent = URL(fileURLWithPath: primary).deletingLastPathComponent().path
        var paths = Set<String>()
        var remaining: Int64 = 64 * 1024 * 1024
        var output: [Location] = []
        for file in files {
            guard validPath(file.path), !file.path.utf8.contains(0), file.path.utf8.count <= 4096,
                  URL(fileURLWithPath: file.path).deletingLastPathComponent().path == parent,
                  paths.insert(file.path).inserted, file.volume == volume, file.size > 0, file.size <= remaining,
                  file.sha256.utf8.count == 64,
                  file.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            remaining -= file.size
            output.append(.init(path: file.path, volume: volume, file: .init(path: file.path, size: file.size, sha256: file.sha256)))
        }
        return paths.contains(primary) ? output : nil
    }

    private static func historyEntry(_ row: OpaquePointer, precise: ISO8601DateFormatter,
                                     standard: ISO8601DateFormatter) -> HistoryEntry? {
        guard let path = text(row, 0, limit: 4096), validPath(path),
              let rawID = text(row, 8, limit: 36), let id = UUID(uuidString: rawID),
              let time = text(row, 9, limit: 64) else { return nil }
        let date = precise.date(from: time) ?? standard.date(from: time)
        guard let date else { return nil }
        let title = TransferJournal.titleForHistory(text(row, 10, limit: 4096))
        let jobID = text(row, 11, limit: 36).flatMap { UUID(uuidString: $0) }
        return HistoryEntry(id: id, completed: date, path: path, title: title,
                            candidate: candidate(row, attemptIndex: 8, manifestIndex: 12), fallbackJobID: jobID)
    }

    private func tableNames(_ db: OpaquePointer) throws -> Set<String> {
        let statement = try Self.prepare(db, """
            SELECT name FROM sqlite_master WHERE type='table' AND name IN
            ('archive_candidates_v1','archive_file_baselines_v1','archive_relinks_v1','archive_output_sets_v1','archive_output_relinks_v1','jobs')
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
        guard let path = text(row, index, limit: 4096), validPath(path),
              let id = text(row, index + 1, limit: 36), let volume = UUID(uuidString: id),
              sqlite3_column_type(row, index + 2) == SQLITE_INTEGER,
              let digest = text(row, index + 3, limit: 64), digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let size = sqlite3_column_int64(row, index + 2)
        guard size > 0 else { return nil }
        return Location(path: path, volume: volume, file: .init(path: path, size: size, sha256: digest))
    }

    private static func validPath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.split(separator: "/").contains("..") &&
            !["part", "ytdl", "aria2"].contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }
}
