import Darwin
import Foundation
import MediaGrabberPOSIX

/// Process-owned recovery records, separate from the fallback DB. They describe
/// observed outcomes, never authorize replay or deletion.
actor TransferJournal {
    struct Record: Codable, Equatable, Identifiable, Sendable {
        enum State: String, Codable, Sendable { case pending, completed, interrupted }
        enum FailureKind: String, Codable, Sendable { case download, authentication }
        struct Relink: Codable, Equatable, Sendable {
            let volumeID: UUID
            let file: TransferDestination.FileEvidence
        }
        struct OutputFolderRelink: Codable, Equatable, Sendable {
            let directory: String
            let volumeID: UUID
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
        var outputFolderRelink: OutputFolderRelink? = nil
        var usesLease: Bool? = nil
        var reviewedTitle: String? = nil
        var archiveAttempt: UUID? = nil
        var batchID: UUID? = nil
        // Keep the old interrupted state readable by earlier builds. This
        // bounded disposition never includes raw worker or account details.
        var failureKind: FailureKind? = nil

        func matchesShared(_ entry: SharedArchiveReader.HistoryEntry) -> Bool {
            guard archiveAttempt == entry.id else { return false }
            if entry.candidate.outputSet != nil { return matchesSharedOutputSet(entry.candidate) }
            guard canRelink, let original = entry.candidate.original else { return false }
            return volumeID == original.volume && fileEvidence?.first == original.file
        }

        func matchesSharedOutputSet(_ candidate: SharedArchiveReader.Candidate) -> Bool {
            // Do not discard an existing journal-only relink when joining a
            // record written by an older app to the shared archive.
            guard let archiveAttempt, candidate.attemptID == archiveAttempt, canRelinkOutputFolder,
                  outputFolderRelink == nil, let volumeID, let fileEvidence, let outputSet = candidate.outputSet,
                  outputSet.count == fileEvidence.count, outputSet.allSatisfy({ $0.volume == volumeID }) else { return false }
            return fileEvidence.sorted { $0.path < $1.path } == outputSet.map(\.file).sorted { $0.path < $1.path }
        }

        var canRelink: Bool {
            state == .completed && files.count == 1 && fileEvidence?.map(\.path) == files
        }

        var canRelinkOutputFolder: Bool {
            guard state == .completed, (2...16).contains(files.count), let fileEvidence,
                  fileEvidence.map(\.path) == files else { return false }
            let folder = URL(fileURLWithPath: directory, isDirectory: true)
            let names = files.map { URL(fileURLWithPath: $0).lastPathComponent }
            return directory.hasPrefix("/") && !directory.utf8.contains(0) &&
                Set(names).count == names.count && zip(files, names).allSatisfy { file, name in
                    !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0) &&
                        file == folder.appendingPathComponent(name).path
                }
        }

        var statusLabel: String {
            switch state {
            case .pending: return "Pending"
            case .completed: return "Completed"
            case .interrupted:
                switch failureKind {
                case .download: return "Failed"
                case .authentication: return "Failed — sign-in required"
                case nil: return "Interrupted"
                }
            }
        }

        var outputLabel: String {
            if let relink { return URL(fileURLWithPath: relink.file.path).lastPathComponent }
            if let first = files.first { return URL(fileURLWithPath: first).lastPathComponent }
            return URL(fileURLWithPath: directory).lastPathComponent
        }

        var itemLabel: String { reviewedTitle ?? outputLabel }

        /// A fresh input suggestion, never a saved URL or replay credential.
        var reviewAgainURL: URL? {
            guard state == .interrupted else { return nil }
            return TransferJournal.freshReviewURL(for: mediaIdentity)
        }

        /// A missing output can suggest a fresh review, never permission to
        /// start a transfer or to replace files at the recorded location.
        func missingFileReviewURL(evidence: TransferDestination.ArchiveEvidence?) -> URL? {
            guard state == .completed, evidence == .missing else { return nil }
            return TransferJournal.freshReviewURL(for: mediaIdentity)
        }

        /// The History snapshot is newest-first. Build a review in attempt
        /// order, then add confirmed items an interrupted batch never attempted.
        /// Without a saved plan, unattempted items stay unknown, not guessed.
        static func batchFreshReview(_ records: [Self], receipt: BatchReceipt,
                                     plan: BatchPlan? = nil) throws -> FreshReviewInput? {
            guard receipt.state != .running else { return nil }
            var review = FreshReviewInput(links: [])
            var seen = Set<String>()
            var attempted = Set<String>()
            var unidentifiedAttempts = 0
            for row in records.reversed() {
                try Task.checkCancellation()
                guard row.batchID == receipt.id else { continue }
                if let identity = row.mediaIdentity { attempted.insert(identity) }
                else { unidentifiedAttempts += 1 }
                guard row.state == .interrupted else { continue }
                guard let link = row.reviewAgainURL?.absoluteString else {
                    review.missingLinkCount += 1
                    continue
                }
                if seen.insert(link).inserted { review.links.append(link) }
                else { review.duplicateLinkCount += 1 }
                if let identity = row.mediaIdentity, plan?.id == receipt.id { review.choices[identity] = plan?.choices?[identity] }
            }
            if receipt.state == .interrupted, let plan, plan.id == receipt.id {
                var unidentified = 0
                for identity in plan.identities {
                    try Task.checkCancellation()
                    guard let identity else { unidentified += 1; continue }
                    guard !attempted.contains(identity) else { continue }
                    guard let link = TransferJournal.freshReviewURL(for: identity)?.absoluteString else {
                        review.missingLinkCount += 1
                        continue
                    }
                    if seen.insert(link).inserted { review.links.append(link) }
                    review.choices[identity] = plan.choices?[identity]
                }
                review.missingLinkCount += max(0, unidentified - unidentifiedAttempts)
            }
            return review.links.isEmpty && review.missingLinkCount == 0 ? nil : review
        }

        static func matching(_ records: [Self], query: String, state: State? = nil) -> [Self] {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return records.filter { $0.matches(term: term, state: state) }
        }

        static func search(_ records: [Self], query: String, state: State? = nil, failed: Bool? = nil,
                           batchID: UUID? = nil) throws -> [Self] {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return try records.filter {
                try Task.checkCancellation()
                return (batchID == nil || $0.batchID == batchID) &&
                    (failed == nil || $0.hasConfirmedFailure == failed) && $0.matches(term: term, state: state)
            }
        }

        var hasConfirmedFailure: Bool { state == .interrupted && failureKind != nil }

        static let pageSize = 200

        static func pageCount(for count: Int) -> Int {
            count / pageSize + (count % pageSize == 0 ? 0 : 1)
        }

        static func page(_ index: Int, of records: [Self]) -> ArraySlice<Self> {
            guard index >= 0, index < pageCount(for: records.count) else { return [] }
            let start = index * pageSize
            return records[start..<min(start + pageSize, records.count)]
        }

        static func restoredPosition(page: Int, selection: UUID?, in records: [Self]) -> (page: Int, selection: UUID?) {
            if let selection, let index = records.firstIndex(where: { $0.id == selection }) {
                return (index / pageSize, selection)
            }
            return (min(max(0, page), max(0, pageCount(for: records.count) - 1)), nil)
        }

        static func attemptOrdinals(_ records: [Self]) throws -> [UUID: Int] {
            // History is newest-first. Number retained native attempts from
            // the oldest without merging distinct outputs or relying on titles.
            var countByIdentity: [String: Int] = [:]
            var ordinalByAttempt: [UUID: Int] = [:]
            for record in records.reversed() {
                try Task.checkCancellation()
                guard let identity = TransferJournal.reviewedMediaIdentity(record.mediaIdentity) else { continue }
                countByIdentity[identity, default: 0] += 1
                if let count = countByIdentity[identity], count > 1 { ordinalByAttempt[record.id] = count }
            }
            return ordinalByAttempt
        }

        private func matches(term: String, state: State?) -> Bool {
            (state == nil || self.state == state) &&
                (term.isEmpty || statusLabel.localizedStandardContains(term) ||
                 itemLabel.localizedStandardContains(term) || directory.localizedStandardContains(term) ||
                 files.contains { $0.localizedStandardContains(term) } ||
                 relink?.file.path.localizedStandardContains(term) == true ||
                 outputFolderRelink?.directory.localizedStandardContains(term) == true)
        }
    }

    enum Failure: Error { case invalidTransition, invalidRecord, relinkNotVerified, leaseUnavailable, verifying }
    struct CheckedFiles: Sendable {
        let status: TransferDestination.ArchiveEvidence
        let verifiedURLs: [URL]
    }
    struct HistorySnapshot: Sendable {
        let records: [Record]
        let unreadableCount: Int
    }
    struct SavedBatchReceipts: Sendable {
        var receipts: [BatchReceipt] = []
        var unreadableCount = 0
        var latestID: UUID? = nil
        var previousID: UUID? = nil
        private static let pageSize = 20

        var choicePageCount: Int { (receipts.count + Self.pageSize - 1) / Self.pageSize }

        func choicePage(_ index: Int) -> Range<Int> {
            guard index >= 0, index < choicePageCount else { return 0..<0 }
            let start = index * Self.pageSize
            return start..<min(start + Self.pageSize, receipts.count)
        }
    }
    enum Admission: Equatable, Sendable {
        case new, missing, existing, storageUnavailable, needsVerification, active, forced, verificationBusy
    }
    enum Preparation: Sendable {
        case held(Admission)
        case reserved(Admission, TransferDestination, UUID)
    }
    private let directory: URL
    private let sharedArchive: SharedArchiveReader?
    private var owned: [UUID: Record] = [:]
    private var leases: [UUID: [Lease]] = [:]
    private var checkingFiles = false
    private var batchReceipts: [UUID: BatchReceipt] = [:]
    private var batchReceiptLease: Lease?
    /// Settled records from earlier scans, reused only while the file on disk
    /// is unchanged. A batch rescans the journal for every item.
    private struct Scanned {
        let stamp: FileStamp
        let record: Record
    }
    private struct FileStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: [Int]
        let changed: [Int]

        init?(_ info: stat) {
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
            (device, inode, size) = (info.st_dev, info.st_ino, info.st_size)
            modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
            changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
        }
    }
    private static let maximumScannedRecords = 10_000
    private var scanned: [UUID: Scanned] = [:]
    /// Lets tests bound the work of a scan without timing it.
    private(set) var recordDecodeCount = 0
    private static let receiptLeaseID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private final class Lease {
        let descriptor: Int32
        init(_ descriptor: Int32) { self.descriptor = descriptor }
        deinit { _ = close(descriptor) }
    }

    init(directory: URL, sharedArchive: SharedArchiveReader? = nil) {
        self.directory = directory
        self.sharedArchive = sharedArchive
    }

    private var latestBatchURL: URL { directory.appendingPathComponent("LatestBatchReceipt-v1.json") }
    private var priorBatchURL: URL { directory.appendingPathComponent("PreviousBatchReceipt-v1.json") }
    private static let archivedBatchPrefix = "BatchReceipt-v1-"

    private func batchPlanURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("BatchPlan-v1-" + id.uuidString).appendingPathExtension("json")
    }

    /// Older batches and finished ones have no plan.
    func batchPlan(for id: UUID) throws -> BatchPlan? {
        let data: Data
        do { data = try boundedRecord(at: batchPlanURL(id)) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return nil }
        let plan = try JSONDecoder().decode(BatchPlan.self, from: data)
        guard plan.id == id, plan.valid else { throw Failure.invalidRecord }
        return plan
    }

    private func archivedBatchURL(_ id: UUID) -> URL {
        directory.appendingPathComponent(Self.archivedBatchPrefix + id.uuidString).appendingPathExtension("json")
    }

    /// The receipt owner holds the rotation lease while writing. Terminal
    /// receipts are immutable, and archived copies exist before aliases rotate.
    private func preserveBatchReceipt(_ receipt: BatchReceipt) throws {
        let path = archivedBatchURL(receipt.id)
        if let existing = try readBatchReceipt(at: path) {
            guard existing == receipt, existing.state != .running else { throw Failure.invalidRecord }
            return
        }
        guard receipt.state != .running else { throw Failure.invalidRecord }
        try JSONEncoder().encode(receipt).write(to: path, options: .atomic)
    }

    func beginBatchReceipt(selectedCount: Int, result: ReviewedTransfer.BatchResult = .init(),
                           planned: [String?] = [], choices: [String: TransferPreferences] = [:]) throws -> UUID {
        try Task.checkCancellation()
        // One receipt owner per journal directory. This lock does not
        // supersede the existing per-item cross-process locks.
        guard batchReceipts.isEmpty,
              let lease = try claimLease(id: Self.receiptLeaseID, identity: nil, create: true) else { throw Failure.verifying }
        let receipt = BatchReceipt(id: UUID(), started: Date(), selectedCount: selectedCount, result: result)
        let plan = BatchPlan(id: receipt.id, identities: planned, choices: choices)
        guard receipt.valid, plan.valid, planned.count <= selectedCount else { throw Failure.invalidRecord }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Preserve the previous outcome before replacing the latest receipt.
        // The receipt lease serializes this with another batch starting.
        if var previous = try readBatchReceipt(at: latestBatchURL) {
            if let older = try readBatchReceipt(at: priorBatchURL), older.id != previous.id {
                try preserveBatchReceipt(older)
            }
            if previous.state == .running {
                previous.state = .interrupted
                previous.interruption = .appClosed
            }
            try preserveBatchReceipt(previous)
            try JSONEncoder().encode(previous).write(to: priorBatchURL, options: .atomic)
        }
        // Save the plan first: a visible receipt then never lacks its items.
        if !planned.isEmpty { try JSONEncoder().encode(plan).write(to: batchPlanURL(receipt.id), options: .atomic) }
        try JSONEncoder().encode(receipt).write(to: latestBatchURL, options: .atomic)
        batchReceipts[receipt.id] = receipt
        batchReceiptLease = lease
        return receipt.id
    }

    func updateBatchReceipt(_ id: UUID, result: ReviewedTransfer.BatchResult,
                            state: BatchReceipt.State = .running, interruption: BatchReceipt.Interruption? = nil) throws {
        guard var receipt = batchReceipts[id] else { throw Failure.invalidTransition }
        defer {
            if state != .running {
                batchReceipts.removeValue(forKey: id)
                batchReceiptLease = nil
            }
        }
        receipt.result = result
        receipt.state = state
        receipt.interruption = interruption
        guard receipt.valid else {
            throw Failure.invalidRecord
        }
        try JSONEncoder().encode(receipt).write(to: latestBatchURL, options: .atomic)
        if state == .running { batchReceipts[id] = receipt }
        // Every item of a finished batch has an outcome. Keep its plan only if
        // a failed item might still need the choices made for it.
        if state == .finished, (result.failed ?? 0) == 0 || (try? batchPlan(for: id))??.choices == nil {
            try? FileManager.default.removeItem(at: batchPlanURL(id))
        }
    }

    func latestBatchReceipt() throws -> BatchReceipt? {
        guard var receipt = try readBatchReceipt(at: latestBatchURL) else { return nil }
        if receipt.state == .running && batchReceipts[receipt.id] == nil,
           let lease = try claimLease(id: Self.receiptLeaseID, identity: nil, create: false) {
            defer { withExtendedLifetime(lease) {} }
            receipt = try JSONDecoder().decode(BatchReceipt.self, from: boundedRecord(at: latestBatchURL))
            guard receipt.valid else { throw Failure.invalidRecord }
            if receipt.state == .running {
                receipt.state = .interrupted
                receipt.interruption = .appClosed
            }
        }
        return receipt
    }

    func previousBatchReceipt(excluding id: UUID?) throws -> BatchReceipt? {
        guard let receipt = try readBatchReceipt(at: priorBatchURL), receipt.id != id else { return nil }
        return receipt
    }

    func savedBatchReceipts() throws -> SavedBatchReceipts {
        try Task.checkCancellation()
        var snapshot = SavedBatchReceipts()
        do {
            if let latest = try latestBatchReceipt() {
                snapshot.latestID = latest.id
                snapshot.receipts.append(latest)
            }
        }
        catch { snapshot.unreadableCount += 1 }
        do {
            if let previous = try previousBatchReceipt(excluding: snapshot.latestID) {
                guard previous.state != .running else { throw Failure.invalidRecord }
                snapshot.previousID = previous.id
                snapshot.receipts.append(previous)
            }
        } catch { snapshot.unreadableCount += 1 }

        let paths: [URL]
        do { paths = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return snapshot }
        let current = Dictionary(uniqueKeysWithValues: snapshot.receipts.map { ($0.id, $0) })
        var archived: [BatchReceipt] = []
        for path in paths {
            try Task.checkCancellation()
            let stem = path.deletingPathExtension().lastPathComponent
            guard path.pathExtension == "json", stem.hasPrefix(Self.archivedBatchPrefix),
                  let id = UUID(uuidString: String(stem.dropFirst(Self.archivedBatchPrefix.count))) else { continue }
            do {
                guard path.lastPathComponent == archivedBatchURL(id).lastPathComponent,
                      let receipt = try readBatchReceipt(at: path), receipt.id == id,
                      receipt.state != .running else { throw Failure.invalidRecord }
                if let alias = current[id] {
                    // A writer might have archived a receipt since the alias
                    // snapshot. A terminal alias, however, must agree.
                    guard alias.state == .running || alias == receipt else { throw Failure.invalidRecord }
                } else {
                    archived.append(receipt)
                }
            } catch { snapshot.unreadableCount += 1 }
        }
        snapshot.receipts.append(contentsOf: archived.sorted {
            $0.started == $1.started ? $0.id.uuidString < $1.id.uuidString : $0.started > $1.started
        })
        return snapshot
    }

    private func readBatchReceipt(at url: URL) throws -> BatchReceipt? {
        let data: Data
        do { data = try boundedRecord(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return nil }
        let receipt = try JSONDecoder().decode(BatchReceipt.self, from: data)
        guard receipt.valid else { throw Failure.invalidRecord }
        return receipt
    }

    /// Reconstruct only known HTTPS video links, never original URL parameters.
    static func freshReviewURL(for key: String?) -> URL? {
        guard let identity = reviewedMediaIdentity(key) else { return nil }
        let parts = identity.split(separator: ":")
        guard parts.count == 3 else { return nil }
        let id = parts[2]
        switch parts[1] {
        case "youtube": return URL(string: "https://www.youtube.com/watch?v=\(id)")
        case "vimeo": return URL(string: "https://vimeo.com/\(id)")
        case "dailymotion" where id.first == "x": return URL(string: "https://www.dailymotion.com/video/\(id)")
        default: return nil
        }
    }

    static func reviewedMediaIdentity(_ key: String?) -> String? {
        guard let key, key.utf8.count <= 64 else { return nil }
        func digit(_ value: UInt8) -> Bool { (48...57).contains(value) }
        func alphanumeric(_ value: UInt8) -> Bool {
            digit(value) || (65...90).contains(value) || (97...122).contains(value)
        }
        if key.hasPrefix("v1:youtube:") {
            let id = key.utf8.dropFirst("v1:youtube:".utf8.count)
            return id.count == 11 && id.allSatisfy { alphanumeric($0) || $0 == 95 || $0 == 45 } ? key : nil
        }
        if key.hasPrefix("v1:vimeo:") {
            let id = key.utf8.dropFirst("v1:vimeo:".utf8.count)
            return (1...20).contains(id.count) && id.first != 48 && id.allSatisfy(digit) ? key : nil
        }
        if key.hasPrefix("v1:dailymotion:") {
            let id = key.utf8.dropFirst("v1:dailymotion:".utf8.count)
            return (2...48).contains(id.count) && (id.first == 120 || id.first == 107) && id.allSatisfy(alphanumeric) ? key : nil
        }
        return nil
    }

    func reviewBatch(_ identities: [String?], continuing previous: ArchiveBatchReview? = nil,
                     volumeAt: @escaping @Sendable (URL) -> UUID? = { TransferDestination.readableLocalVolume($0) }) async throws -> ArchiveBatchReview {
        guard identities.count <= PreviewState.maximumPreviewRows else { throw Failure.invalidRecord }
        let active = Set(owned.values.compactMap(\.mediaIdentity))
        let keys = ArchiveBatchReview.pendingIdentities(identities, continuing: previous).subtracting(active)
        let journal = try archiveHistorySnapshot(for: keys)
        let local = Dictionary(grouping: journal.records, by: { $0.mediaIdentity ?? "" })
        let archive = sharedArchive
        return try await runExplicitProbe {
            let shared = try archive?.snapshots(keys) ?? [:]
            let deadline = DispatchTime.now() + .seconds(8)
            var remaining = 32
            return try ArchiveBatchReview.evaluate(identities, active: active, continuing: previous) { key in
                let records = local[key] ?? []
                let evidence = shared[key]
                if records.isEmpty && evidence == nil { return journal.unreadableCount == 0 ? .new : .needsVerification }
                guard remaining > 0, DispatchTime.now() < deadline else { return nil }
                remaining -= 1
                let boundedVolume: @Sendable (URL) -> UUID? = { url in
                    guard !Task.isCancelled, DispatchTime.now() < deadline else { return nil }
                    return volumeAt(url)
                }
                let native: Admission = records.isEmpty ? .new : Self.classify(records, force: false, volumeAt: boundedVolume)
                if DispatchTime.now() >= deadline { return nil }
                // A verified copy makes other locations irrelevant to this review.
                if native == .existing { return .existing }
                let fallback = evidence?.admission(force: false, excluding: Self.partialSharedAttempts(records, in: evidence),
                                                   volumeAt: boundedVolume) ?? .new
                if DispatchTime.now() >= deadline { return nil }
                let outcome = Self.mergeAdmission(native, fallback)
                if journal.unreadableCount != 0 && outcome == .missing { return .needsVerification }
                return outcome
            }
        }
    }

    func admission(
        for mediaIdentity: String?, force: Bool,
        volumeAt: @escaping @Sendable (URL) -> UUID? = { TransferDestination.readableLocalVolume($0) }
    ) async throws -> Admission {
        try Task.checkCancellation()
        guard let key = Self.reviewedMediaIdentity(mediaIdentity) else { return .new }
        if owned.values.contains(where: { $0.mediaIdentity == key }) { return .active }
        let snapshot = try archiveHistorySnapshot(for: [key])
        guard snapshot.unreadableCount == 0 else { return .needsVerification }
        let locations = snapshot.records
        let archive = sharedArchive
        guard !locations.isEmpty || archive != nil else { return .new }
        guard !checkingFiles else { return .verificationBusy }
        let decision: Admission = try await runExplicitProbe { () -> Admission in
            // Linked records are classified by the archive, except if the
            // archive row was never published or lacks matching evidence.
            var local: [Record] = []
            do {
                for record in locations.prefix(4) {
                    if let archive, let attempt = record.archiveAttempt,
                       let entry = try archive.historyEntry(attempt), record.canRelink, record.matchesShared(entry) { continue }
                    local.append(record)
                }
            } catch { return .needsVerification }
            let native: Admission = local.isEmpty && locations.count <= 4 ? .new :
                Self.classify(local, force: force, volumeAt: volumeAt, truncated: locations.count > 4)
            guard let archive else { return native }
            guard !Task.isCancelled else { return .needsVerification }
            // Avoid a second filesystem probe when a local-journal copy is
            // already verified. Force still uses a fresh attempt directory.
            if native == .existing || native == .forced { return native }
            do {
                let snapshot = try archive.snapshot(key)
                let fallback = snapshot.admission(force: force, excluding: Self.partialSharedAttempts(locations, in: snapshot),
                                                  volumeAt: volumeAt)
                guard !Task.isCancelled, try archive.snapshot(key) == snapshot else { return .needsVerification }
                return Self.mergeAdmission(native, fallback)
            } catch {
                return .needsVerification
            }
        }
        if owned.values.contains(where: { $0.mediaIdentity == key }) { return .active }
        let newest = try archiveHistorySnapshot(for: [key])
        guard newest.unreadableCount == 0, newest.records == locations else {
            return .needsVerification
        }
        return decision
    }

    private static func partialSharedAttempts(_ records: [Record], in snapshot: SharedArchiveReader.Snapshot?) -> Set<UUID> {
        // The shared candidate may be used only if its entire set agrees;
        // a legacy primary-only row cannot conceal a missing sidecar.
        Set(records.compactMap { record in
            guard record.files.count > 1, let attempt = record.archiveAttempt,
                  snapshot?.candidates.contains(where: { record.matchesSharedOutputSet($0) }) != true else { return nil }
            return attempt
        })
    }

    private static func mergeAdmission(_ native: Admission, _ fallback: Admission) -> Admission {
        switch (native, fallback) {
        case (_, .existing), (_, .forced): return fallback
        case (.storageUnavailable, _), (_, .storageUnavailable): return .storageUnavailable
        case (.needsVerification, _), (_, .needsVerification): return .needsVerification
        case (.missing, _), (_, .missing): return .missing
        default: return native
        }
    }

    private static func classify(
        _ locations: [Record], force: Bool, volumeAt: @escaping @Sendable (URL) -> UUID?, truncated: Bool = false
    ) -> Admission {
        var sawUnavailable = false
        // Cap volume and hash probes per review; this journal is not the
        // indexed batch archive and does not yet admit playlists.
        var sawUnverified = truncated || locations.count > 4
        for record in locations.prefix(4) {
            if Task.isCancelled { return .needsVerification }
            switch Self.checkFiles(of: record, volumeAt: volumeAt).status {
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
    ) async throws {
        try Task.checkCancellation()
        guard !checkingFiles else { throw Failure.verifying }
        // Use a dedicated lock even for legacy completed records. Relinking
        // one item need not read every journal entry, nor race a second UI
        // process writing an older copy of the same record.
        guard let lease = try claimLease(id: id, identity: nil, create: true) else {
            throw Failure.leaseUnavailable
        }
        defer { withExtendedLifetime(lease) {} }
        var record = try readRecord(id)
        guard record.canRelink, let original = record.fileEvidence?.first else {
            throw Failure.relinkNotVerified
        }
        let archive = sharedArchive
        let expectedRecord = record
        let verified = try await runExplicitProbe { () -> (UUID, TransferDestination.FileEvidence)? in
            if let archive, let attempt = expectedRecord.archiveAttempt,
               let entry = try archive.historyEntry(attempt), expectedRecord.matchesShared(entry) {
                // SQLite is authoritative for the shared case. Do not create
                // a second independently writable relink in the journal.
                try archive.relink(entry, to: selected, volumeAt: volumeAt)
                return nil
            }
            guard let value = TransferDestination.verifyRelink(selected, expected: original, volumeAt: volumeAt) else {
                throw Failure.relinkNotVerified
            }
            return value
        }
        guard let (volume, evidence) = verified else { return }
        guard try readRecord(id) == record else { throw Failure.invalidTransition }
        record.relink = .init(volumeID: volume, file: evidence)
        try JSONEncoder().encode(record).write(to: url(id), options: .atomic)
    }

    func checkCompletedFiles(
        _ id: UUID, volumeAt: @escaping @Sendable (URL) -> UUID? = { TransferDestination.readableLocalVolume($0) }
    ) async throws -> TransferDestination.ArchiveEvidence {
        let checked = try await checkedCompletedFiles(id, volumeAt: volumeAt)
        return checked.status
    }

    func relinkOutputFolder(
        _ expected: Record, to selected: URL,
        volumeAt: @escaping @Sendable (URL) -> UUID? = { TransferDestination.readableLocalVolume($0) }
    ) async throws {
        try Task.checkCancellation()
        guard !checkingFiles else { throw Failure.verifying }
        let id = expected.id
        guard let lease = try claimLease(id: id, identity: nil, create: true) else { throw Failure.leaseUnavailable }
        defer { withExtendedLifetime(lease) {} }
        var record = try readRecord(id)
        guard record == expected else { throw Failure.invalidTransition }
        guard expected.canRelinkOutputFolder, selected.isFileURL,
              selected.host == nil || selected.host == "" || selected.host == "localhost",
              !selected.path.utf8.contains(0) else { throw Failure.relinkNotVerified }
        let archive = sharedArchive
        let replacement = try await runExplicitProbe {
            if let archive, let attempt = expected.archiveAttempt, let entry = try archive.historyEntry(attempt),
               expected.matchesSharedOutputSet(entry.candidate) { throw Failure.invalidTransition }
            let folder = selected.resolvingSymlinksInPath()
            guard let volume = volumeAt(folder) else { throw Failure.relinkNotVerified }
            let candidate = Record.OutputFolderRelink(directory: folder.path, volumeID: volume)
            guard Self.checkOutputFolder(of: expected, link: candidate, volumeAt: volumeAt)?.status == .verified else {
                throw Failure.relinkNotVerified
            }
            return candidate
        }
        guard try readRecord(id) == record else { throw Failure.invalidTransition }
        record.outputFolderRelink = replacement
        try JSONEncoder().encode(record).write(to: url(id), options: .atomic)
    }

    func recentSharedHistory() async throws -> SharedArchiveReader.RecentHistory {
        guard let archive = sharedArchive else { return .init() }
        let read = Task.detached(priority: .utility) { try archive.recentHistory() }
        return try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
    }

    func relinkSharedHistory(
        _ entry: SharedArchiveReader.HistoryEntry, to selected: URL,
        volumeAt: @escaping @Sendable (URL) -> UUID? = { TransferDestination.readableLocalVolume($0) }
    ) async throws {
        guard let archive = sharedArchive else { throw Failure.invalidRecord }
        try await runExplicitProbe {
            if entry.candidate.outputSet != nil {
                try archive.relinkOutputFolder(entry, to: selected, volumeAt: volumeAt)
            } else {
                try archive.relink(entry, to: selected, volumeAt: volumeAt)
            }
        }
    }

    func checkedSharedHistoryFiles(
        _ entry: SharedArchiveReader.HistoryEntry,
        volumeAt: @escaping @Sendable (URL) -> UUID? = { TransferDestination.readableLocalVolume($0) }
    ) async throws -> CheckedFiles {
        guard let archive = sharedArchive else { throw Failure.invalidRecord }
        return try await runExplicitProbe {
            guard try archive.historyEntry(entry.id) == entry else { throw Failure.invalidTransition }
            let checked = entry.check(volumeAt: volumeAt)
            guard try archive.historyEntry(entry.id) == entry else { throw Failure.invalidTransition }
            return checked
        }
    }

    func checkedCompletedFiles(
        _ id: UUID, volumeAt: @escaping @Sendable (URL) -> UUID? = { TransferDestination.readableLocalVolume($0) }
    ) async throws -> CheckedFiles {
        try Task.checkCancellation()
        guard !checkingFiles else { throw Failure.verifying }
        let record = try readRecord(id)
        guard record.state == .completed else { throw Failure.invalidTransition }
        let archive = sharedArchive
        let checked = try await runExplicitProbe {
            if let archive, let attempt = record.archiveAttempt,
               let entry = try archive.historyEntry(attempt), record.matchesShared(entry) {
                let checked = entry.check(volumeAt: volumeAt)
                guard try archive.historyEntry(attempt) == entry else { throw Failure.invalidTransition }
                return checked
            }
            return Self.checkFiles(of: record, volumeAt: volumeAt)
        }
        guard try readRecord(id) == record else { throw Failure.invalidTransition }
        return checked
    }

    private func runExplicitProbe<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard !checkingFiles else { throw Failure.verifying }
        checkingFiles = true
        defer { checkingFiles = false }
        // Let the journal handle unrelated requests while storage responds.
        // Windows sharing this journal still have one explicit probe slot.
        let probe = Task.detached(priority: .utility, operation: work)
        let value = try await withTaskCancellationHandler {
            try await probe.value
        } onCancel: {
            probe.cancel()
        }
        try Task.checkCancellation()
        return value
    }

    private static func checkFiles(
        of record: Record, volumeAt: @escaping @Sendable (URL) -> UUID?
    ) -> CheckedFiles {
        var linked: TransferDestination.ArchiveEvidence?
        if let link = record.outputFolderRelink {
            let checked = checkOutputFolder(of: record, link: link, volumeAt: volumeAt)
            if let checked, checked.status == .verified { return checked }
            linked = checked?.status ?? .unverified
        }
        if let relink = record.relink, record.canRelink, let original = record.fileEvidence?.first,
           original.size == relink.file.size, original.sha256 == relink.file.sha256 {
            let folder = URL(fileURLWithPath: relink.file.path).deletingLastPathComponent().path
            linked = TransferDestination.recheckArchive(directory: folder, volumeID: relink.volumeID,
                files: [relink.file.path], evidence: [relink.file], volumeAt: volumeAt)
            if linked == .verified {
                return CheckedFiles(status: .verified, verifiedURLs: [URL(fileURLWithPath: relink.file.path)])
            }
        }
        let original = record.volumeID.map {
            TransferDestination.recheckArchive(directory: record.directory, volumeID: $0, files: record.files,
                evidence: record.fileEvidence, volumeAt: volumeAt)
        } ?? .unverified
        if original == .verified {
            return CheckedFiles(status: .verified, verifiedURLs: record.files.map { URL(fileURLWithPath: $0) })
        }
        if original == .unavailable || linked == .unavailable {
            return CheckedFiles(status: .unavailable, verifiedURLs: [])
        }
        let missing = original == .missing && (linked == nil || linked == .missing)
        return CheckedFiles(status: missing ? .missing : .unverified, verifiedURLs: [])
    }

    private static func checkOutputFolder(
        of record: Record, link: Record.OutputFolderRelink, volumeAt: @escaping @Sendable (URL) -> UUID?
    ) -> CheckedFiles? {
        guard record.canRelinkOutputFolder, let originals = record.fileEvidence else { return nil }
        let folder = URL(fileURLWithPath: link.directory, isDirectory: true)
        let mapped = originals.map { original in
            let name = URL(fileURLWithPath: original.path).lastPathComponent
            return TransferDestination.FileEvidence(path: folder.appendingPathComponent(name).path,
                                                   size: original.size, sha256: original.sha256)
        }
        let paths = mapped.map(\.path)
        let status = TransferDestination.recheckArchive(directory: link.directory, volumeID: link.volumeID,
            files: paths, evidence: mapped, volumeAt: volumeAt)
        return CheckedFiles(status: status, verifiedURLs: status == .verified ? paths.map { URL(fileURLWithPath: $0) } : [])
    }

    /// Retain the identity lease during background verification and the
    /// subsequent reservation so another window cannot start the same item.
    func prepare(
        in parent: URL, mediaIdentity: String?, force: Bool, reviewedTitle: String? = nil,
        confirmedParent: TransferDestination.ConfirmedParent? = nil, batchID: UUID? = nil,
        volumeAt: @escaping @Sendable (URL) -> UUID? = { TransferDestination.readableLocalVolume($0) }
    ) async throws -> Preparation {
        let identity = Self.reviewedMediaIdentity(mediaIdentity)
        let id = UUID()
        guard let identityLease = try claimLease(id: id, identity: identity, create: true) else { return .held(.active) }
        let decision = try await admission(for: identity, force: force, volumeAt: volumeAt)
        switch decision {
        case .new, .missing, .forced: break
        case .existing, .storageUnavailable, .needsVerification, .active, .verificationBusy: return .held(decision)
        }
        try Task.checkCancellation()
        let destination = try TransferDestination.reserve(in: parent, confirmedParent: confirmedParent)
        let record = try begin(destination: destination, mediaIdentity: identity, id: id,
                               identityLease: identityLease, reviewedTitle: reviewedTitle, batchID: batchID)
        return .reserved(decision, destination, record)
    }

    func begin(destination: TransferDestination, mediaIdentity: String? = nil) throws -> UUID {
        let id = UUID()
        let identity = Self.reviewedMediaIdentity(mediaIdentity)
        guard let lease = try claimLease(id: id, identity: identity, create: true) else {
            throw Failure.leaseUnavailable
        }
        return try begin(destination: destination, mediaIdentity: identity, id: id, identityLease: lease)
    }

    private func begin(destination: TransferDestination, mediaIdentity: String?, id: UUID,
                       identityLease: Lease, reviewedTitle: String? = nil, batchID: UUID? = nil) throws -> UUID {
        let held: [Lease]
        if mediaIdentity != nil {
            guard let attemptLease = try claimLease(id: id, identity: nil, create: true) else {
                throw Failure.leaseUnavailable
            }
            held = [attemptLease, identityLease]
        } else {
            held = [identityLease]
        }
        let record = Record(id: id, directory: destination.directory.path, started: Date(), volumeID: destination.volumeID,
                            mediaIdentity: mediaIdentity, state: .pending, files: [], usesLease: true,
                            reviewedTitle: Self.titleForHistory(reviewedTitle), batchID: batchID)
        let temporary = directory.appendingPathComponent(".\(id.uuidString).pending")
        try JSONEncoder().encode(record).write(to: temporary, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.linkItem(at: temporary, to: url(id))
        owned[id] = record
        leases[id] = held
        return id
    }

    static func titleForHistory(_ title: String?) -> String? {
        guard let title else { return nil }
        let bounded = String(title.unicodeScalars.prefix(512))
        let clean = bounded.components(separatedBy: .controlCharacters.union(.whitespacesAndNewlines))
            .filter { !$0.isEmpty }.joined(separator: " ")
        return clean.isEmpty ? nil : clean
    }

    func stopTracking(_ id: UUID) {
        // Keep the record for recovery, including an uncertain final output.
        owned.removeValue(forKey: id)
        leases.removeValue(forKey: id)
    }

    func fail(_ id: UUID, kind: Record.FailureKind) throws {
        guard var record = owned[id], record.state == .pending else { throw Failure.invalidTransition }
        record.state = .interrupted
        record.failureKind = kind
        try JSONEncoder().encode(record).write(to: url(id), options: .atomic)
        stopTracking(id)
    }

    func complete(_ id: UUID, files: [String], fileEvidence: [TransferDestination.FileEvidence]?,
                  archiveAttempt: UUID? = nil) throws {
        guard var record = owned[id], record.state == .pending, !files.isEmpty else {
            throw Failure.invalidTransition
        }
        guard fileEvidence == nil || fileEvidence?.map(\.path) == files else {
            throw Failure.invalidRecord
        }
        record.state = .completed
        record.files = files
        record.fileEvidence = fileEvidence
        record.archiveAttempt = archiveAttempt
        try JSONEncoder().encode(record).write(to: url(id), options: .atomic)
        owned.removeValue(forKey: id)
        leases.removeValue(forKey: id)
    }

    func recover() throws -> [Record] {
        let snapshot = try historySnapshot()
        // A damaged record may conceal an existing download. Admission must
        // not treat a partial snapshot as an empty or complete archive.
        guard snapshot.unreadableCount == 0 else { throw Failure.invalidRecord }
        return snapshot.records
    }

    func historySnapshot() throws -> HistorySnapshot {
        try scanHistory { _ in true }
    }

    /// Archive checks still validate every record, including pending leases
    /// and unreadable rows, but never retain or sort unrelated history.
    func archiveHistorySnapshot(for identities: Set<String>) throws -> HistorySnapshot {
        try scanHistory { record in
            guard record.state == .completed, let key = record.mediaIdentity else { return false }
            return identities.contains(key)
        }
    }

    private func scanHistory(retaining include: (Record) -> Bool) throws -> HistorySnapshot {
        let candidates: [URL]
        do {
            candidates = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return HistorySnapshot(records: [], unreadableCount: 0)
        }
        var records: [Record] = []
        var unreadable = 0
        var present = Set<UUID>()
        for path in candidates {
            try Task.checkCancellation()
            guard path.pathExtension == "json", let id = UUID(uuidString: path.deletingPathExtension().lastPathComponent) else {
                continue
            }
            do {
                guard path.lastPathComponent == url(id).lastPathComponent else { throw Failure.invalidRecord }
                present.insert(id)
                let record = try recoverRecord(id)
                if include(record) { records.append(record) }
            } catch {
                unreadable += 1
            }
        }
        if scanned.count > present.count { scanned = scanned.filter { present.contains($0.key) } }
        return HistorySnapshot(records: records.sorted {
            if $0.started == $1.started { return $0.id.uuidString < $1.id.uuidString }
            return $0.started > $1.started
        }, unreadableCount: unreadable)
    }

    private func recoverRecord(_ id: UUID) throws -> Record {
        var record = try scannedRecord(id)
        guard record.state == .pending && owned[id] == nil else { return record }
        if record.usesLease != true {
            record.state = .interrupted
        } else if let lease = try claimLease(id: id, identity: nil, create: false) {
            // Completion may have replaced the snapshot before the owner
            // released the lock. Re-read under the lease.
            defer { withExtendedLifetime(lease) {} }
            record = try readRecord(id)
            if record.state == .pending { record.state = .interrupted }
        }
        return record
    }

    /// For whole-journal scans only. Anything about to rewrite a record uses
    /// `readRecord`, which always reads the file.
    private func scannedRecord(_ id: UUID) throws -> Record {
        var info = stat()
        if let known = scanned[id], lstat(url(id).path, &info) == 0, FileStamp(info) == known.stamp { return known.record }
        scanned.removeValue(forKey: id)
        var stamp: FileStamp?
        let record = try readRecord(id, stamp: &stamp)
        // A pending record's outcome depends on its lease, not its contents.
        if let stamp, record.state != .pending, scanned.count < Self.maximumScannedRecords {
            scanned[id] = Scanned(stamp: stamp, record: record)
        }
        return record
    }

    private func readRecord(_ id: UUID) throws -> Record {
        var stamp: FileStamp?
        return try readRecord(id, stamp: &stamp)
    }

    private func readRecord(_ id: UUID, stamp: inout FileStamp?) throws -> Record {
        recordDecodeCount += 1
        let record = try JSONDecoder().decode(Record.self, from: boundedRecord(at: url(id), stamp: &stamp))
        guard record.id == id else { throw Failure.invalidRecord }
        return record
    }

    private func boundedRecord(at path: URL) throws -> Data {
        var stamp: FileStamp?
        return try boundedRecord(at: path, stamp: &stamp)
    }

    /// The stamp is set only if the file did not change while it was read.
    private func boundedRecord(at path: URL, stamp: inout FileStamp?) throws -> Data {
        let fd = open(path.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { throw CocoaError(.fileReadNoSuchFile) }
            throw Failure.invalidRecord
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw Failure.invalidRecord
        }
        let bytes = try file.read(upToCount: 2_097_153) ?? Data()
        guard bytes.count <= 2_097_152 else { throw Failure.invalidRecord }
        var after = stat()
        if let before = FileStamp(info), fstat(fd, &after) == 0, FileStamp(after) == before { stamp = before }
        return bytes
    }

    private func claimLease(id: UUID, identity: String?, create: Bool) throws -> Lease? {
        let folder: URL
        if identity != nil, let archive = sharedArchive {
            folder = archive.database.deletingLastPathComponent().appendingPathComponent(".archive-leases-v1", isDirectory: true)
        } else {
            folder = directory.appendingPathComponent(".leases", isDirectory: true)
        }
        if create { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                           attributes: [.posixPermissions: 0o700]) }
        let folderFD = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folderFD >= 0 else { throw Failure.leaseUnavailable }
        defer { _ = close(folderFD) }
        // Encode the key so case-insensitive filesystems don't conflate
        // distinct case-sensitive platform IDs.
        let name = identity.map { $0.utf8.map { String(format: "%02x", $0) }.joined() } ?? id.uuidString
        let fd = mg_openat(folderFD, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (create ? O_CREAT : 0), 0o600)
        guard fd >= 0 else { throw Failure.leaseUnavailable }
        let lease = Lease(fd)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_uid == geteuid(), info.st_nlink == 1 else { throw Failure.leaseUnavailable }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return lease }
        if errno == EWOULDBLOCK { return nil }
        throw Failure.leaseUnavailable
    }

    private func url(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }
}
