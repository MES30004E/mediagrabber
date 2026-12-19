import Foundation

/// Process-owned recovery records, separate from the fallback DB. They describe
/// observed outcomes, never authorize replay or deletion.
actor TransferJournal {
    struct Record: Codable, Equatable, Identifiable, Sendable {
        enum State: String, Codable, Sendable { case pending, completed, interrupted }
        struct Relink: Codable, Equatable, Sendable {
            let volumeID: UUID
            let file: TransferDestination.FileEvidence
        }
        let id: UUID
        let directory: String
        let started: Date
        var volumeID: UUID? = nil
        var mediaIdentity: String? = nil
        var state: State
        var files: [String]
        var fileEvidence: [TransferDestination.FileEvidence]? = nil
        var relink: Relink? = nil

        var canRelink: Bool {
            state == .completed && files.count == 1 && fileEvidence?.map(\.path) == files
        }

        var statusLabel: String {
            switch state {
            case .pending: return "Pending"
            case .completed: return "Completed"
            case .interrupted: return "Interrupted"
            }
        }

        var outputLabel: String {
            if let relink { return URL(fileURLWithPath: relink.file.path).lastPathComponent }
            if let first = files.first { return URL(fileURLWithPath: first).lastPathComponent }
            return URL(fileURLWithPath: directory).lastPathComponent
        }

        static func matching(_ records: [Self], query: String) -> [Self] {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { return records }
            return records.filter {
                $0.statusLabel.localizedStandardContains(term) ||
                $0.directory.localizedStandardContains(term) ||
                $0.files.contains { $0.localizedStandardContains(term) } ||
                $0.relink?.file.path.localizedStandardContains(term) == true
            }
        }
    }

    enum Failure: Error { case invalidTransition, invalidRecord, relinkNotVerified }
    enum Admission: Equatable, Sendable { case new, missing, existing, storageUnavailable, needsVerification, active, forced }
    enum Preparation: Sendable {
        case held(Admission)
        case reserved(Admission, TransferDestination, UUID)
    }
    private let directory: URL
    private var owned: [UUID: Record] = [:]

    init(directory: URL) { self.directory = directory }

    static func reviewedMediaIdentity(_ key: String?) -> String? {
        key.flatMap { $0.range(of: #"\Av1:youtube:[A-Za-z0-9_-]{11}\z"#, options: .regularExpression) != nil ? $0 : nil }
    }

    func admission(
        for mediaIdentity: String?, force: Bool,
        volumeAt: @escaping @Sendable (URL) -> UUID? = { TransferDestination.readableLocalVolume($0) }
    ) throws -> Admission {
        try Task.checkCancellation()
        guard let key = Self.reviewedMediaIdentity(mediaIdentity) else { return .new }
        if owned.values.contains(where: { $0.mediaIdentity == key }) { return .active }
        let locations = try recover().filter { $0.mediaIdentity == key && $0.state == .completed }
        guard !locations.isEmpty else { return .new }
        var sawUnavailable = false
        // Cap volume and hash probes per review; this journal is not the
        // indexed batch archive and does not yet admit playlists.
        var sawUnverified = locations.count > 4
        for record in locations.prefix(4) {
            try Task.checkCancellation()
            if let relink = record.relink, record.canRelink, let original = record.fileEvidence?.first,
               original.size == relink.file.size, original.sha256 == relink.file.sha256 {
                let folder = URL(fileURLWithPath: relink.file.path).deletingLastPathComponent().path
                switch TransferDestination.recheckArchive(directory: folder, volumeID: relink.volumeID,
                    files: [relink.file.path], evidence: [relink.file], volumeAt: volumeAt) {
                case .verified: return force ? .forced : .existing
                case .unavailable: sawUnavailable = true
                case .unverified: sawUnverified = true
                case .missing: break
                }
            }
            guard let volumeID = record.volumeID else { sawUnverified = true; continue }
            switch TransferDestination.recheckArchive(directory: record.directory,
                volumeID: volumeID, files: record.files, evidence: record.fileEvidence, volumeAt: volumeAt) {
            case .verified: return force ? .forced : .existing
            case .unavailable: sawUnavailable = true
            case .unverified: sawUnverified = true
            case .missing: break
            }
        }
        if sawUnavailable { return .storageUnavailable }
        return sawUnverified ? .needsVerification : .missing
    }

    func relink(
        _ id: UUID, to selected: URL,
        volumeAt: @escaping @Sendable (URL) -> UUID? = { TransferDestination.readableLocalVolume($0) }
    ) throws {
        try Task.checkCancellation()
        guard var record = try recover().first(where: { $0.id == id }),
              record.canRelink, let original = record.fileEvidence?.first,
              let (volume, evidence) = TransferDestination.verifyRelink(selected, expected: original, volumeAt: volumeAt)
        else { throw Failure.relinkNotVerified }
        try Task.checkCancellation()
        record.relink = .init(volumeID: volume, file: evidence)
        try JSONEncoder().encode(record).write(to: url(id), options: .atomic)
    }

    /// Keep the archive decision, reservation and ownership claim in one actor
    /// turn, so a second native window cannot start from a stale decision.
    func prepare(in parent: URL, mediaIdentity: String?, force: Bool) throws -> Preparation {
        let identity = Self.reviewedMediaIdentity(mediaIdentity)
        let decision = try admission(for: identity, force: force)
        switch decision {
        case .new, .missing, .forced: break
        case .existing, .storageUnavailable, .needsVerification, .active: return .held(decision)
        }
        try Task.checkCancellation()
        let destination = try TransferDestination.reserve(in: parent)
        let record = try begin(destination: destination, mediaIdentity: identity)
        return .reserved(decision, destination, record)
    }

    func begin(destination: TransferDestination, mediaIdentity: String? = nil) throws -> UUID {
        guard mediaIdentity == nil || !owned.values.contains(where: { $0.mediaIdentity == mediaIdentity }) else {
            throw Failure.invalidTransition
        }
        let id = UUID()
        let record = Record(id: id, directory: destination.directory.path, started: Date(), volumeID: destination.volumeID,
                            mediaIdentity: mediaIdentity, state: .pending, files: [])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(id.uuidString).pending")
        try JSONEncoder().encode(record).write(to: temporary, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.linkItem(at: temporary, to: url(id))
        owned[id] = record
        return id
    }

    func stopTracking(_ id: UUID) {
        // Keep the record for recovery, including an uncertain final output.
        owned.removeValue(forKey: id)
    }

    func complete(_ id: UUID, files: [String], fileEvidence: [TransferDestination.FileEvidence]?) throws {
        guard var record = owned[id], record.state == .pending, !files.isEmpty else {
            throw Failure.invalidTransition
        }
        guard fileEvidence == nil || fileEvidence?.map(\.path) == files else {
            throw Failure.invalidRecord
        }
        record.state = .completed
        record.files = files
        record.fileEvidence = fileEvidence
        try JSONEncoder().encode(record).write(to: url(id), options: .atomic)
        owned.removeValue(forKey: id)
    }

    func recover() throws -> [Record] {
        let candidates: [URL]
        do {
            candidates = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return []
        }
        return try candidates.compactMap { path in
            guard path.pathExtension == "json", let id = UUID(uuidString: path.deletingPathExtension().lastPathComponent) else {
                return nil
            }
            let info = try path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true && info.isSymbolicLink != true else { throw Failure.invalidRecord }
            let handle = try FileHandle(forReadingFrom: path)
            defer { try? handle.close() }
            let bytes = try handle.read(upToCount: 2_097_153) ?? Data()
            guard bytes.count <= 2_097_152 else { throw Failure.invalidRecord }
            var record = try JSONDecoder().decode(Record.self, from: bytes)
            guard record.id == id else { throw Failure.invalidRecord }
            if record.state == .pending && owned[id] == nil { record.state = .interrupted }
            return record
        }.sorted { $0.started > $1.started }
    }

    private func url(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }
}
