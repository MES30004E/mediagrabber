import Foundation

/// Process-owned recovery records, separate from the fallback DB. They describe
/// observed outcomes, never authorize replay or deletion.
actor TransferJournal {
    struct Record: Codable, Equatable, Identifiable {
        enum State: String, Codable { case pending, completed, interrupted }
        let id: UUID
        let directory: String
        let started: Date
        var volumeID: UUID? = nil
        var mediaIdentity: String? = nil
        var state: State
        var files: [String]
        var fileEvidence: [TransferDestination.FileEvidence]? = nil

        var statusLabel: String {
            switch state {
            case .pending: return "Pending"
            case .completed: return "Completed"
            case .interrupted: return "Interrupted"
            }
        }

        var outputLabel: String {
            if let first = files.first { return URL(fileURLWithPath: first).lastPathComponent }
            return URL(fileURLWithPath: directory).lastPathComponent
        }

        static func matching(_ records: [Self], query: String) -> [Self] {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { return records }
            return records.filter {
                $0.statusLabel.localizedStandardContains(term) ||
                $0.directory.localizedStandardContains(term) ||
                $0.files.contains { $0.localizedStandardContains(term) }
            }
        }
    }

    enum Failure: Error { case invalidTransition, invalidRecord }
    private let directory: URL
    private var owned: [UUID: Record] = [:]

    init(directory: URL) { self.directory = directory }

    func reserveDestination(in parent: URL) throws -> TransferDestination {
        try Task.checkCancellation()
        return try TransferDestination.reserve(in: parent)
    }

    func begin(destination: TransferDestination, mediaIdentity: String? = nil) throws -> UUID {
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
