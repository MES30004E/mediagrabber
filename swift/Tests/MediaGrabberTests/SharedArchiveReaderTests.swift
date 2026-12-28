import CryptoKit
import Darwin
import Foundation
import MediaGrabberSQLite
import XCTest
@testable import MediaGrabber

final class SharedArchiveReaderTests: XCTestCase {
    func testReviewedIdentityAcceptsOnlyExactASCIIVideoIdentifiers() {
        XCTAssertEqual(TransferJournal.reviewedMediaIdentity("v1:youtube:AbCdEF123_-"), "v1:youtube:AbCdEF123_-")
        XCTAssertEqual(TransferJournal.reviewedMediaIdentity("v1:vimeo:123456789"), "v1:vimeo:123456789")
        XCTAssertEqual(TransferJournal.reviewedMediaIdentity("v1:dailymotion:kAb1Cd2Ef3"), "v1:dailymotion:kAb1Cd2Ef3")
        XCTAssertEqual(TransferJournal.reviewedMediaIdentity("v1:dailymotion:xabc123"), "v1:dailymotion:xabc123")
        for value in ["v1:youtube:AAAAAAAAAA", "v1:youtube:AAAAAAAAAAAA", "v1:youtube:AAAAAAAAAAé",
                      "v1:youtube:AAAAAAAAAAA\n", "v1:youtube:AAAAAAAAAA/", "V1:youtube:AAAAAAAAAAA",
                      "v1:vimeo:0123", "v1:vimeo:١٢٣", "v1:vimeo:123\n", "v1:vimeo:123456789012345678901",
                      "v1:dailymotion:xabc123_private", "v1:dailymotion:other123", "v1:dailymotion:x",
                      "v1:dailymotion:x" + String(repeating: "a", count: 48), "v1:Vimeo:123", "v1:generic:123"] {
            XCTAssertNil(TransferJournal.reviewedMediaIdentity(value))
        }
    }

    func testReviewOfFiveThousandRowsOnlyInspectsUniqueKnownIdentities() throws {
        let keys = (0..<2_500).map { "v1:youtube:\(String(format: "%011d", $0))" }
        let selections: [String?] = (keys + keys).map(Optional.some)
        var probes = 0
        let review = try ArchiveBatchReview.evaluate(selections, active: []) { _ in
            defer { probes += 1 }
            switch probes % 3 {
            case 0: return .existing
            case 1: return .missing
            default: return .storageUnavailable
            }
        }
        XCTAssertEqual(probes, 2_500)
        XCTAssertEqual(review.decisions.count, 5_000)
        XCTAssertEqual(review.labels.count, 5_000)
        XCTAssertEqual(review.existing, 834)
        XCTAssertEqual(review.missing, 833)
        XCTAssertEqual(review.unavailable, 833)
        XCTAssertEqual(review.repeated, 2_500)
        XCTAssertEqual(review.readyCount, 833)
        XCTAssertTrue(review.decisions.suffix(2_500).allSatisfy { $0 == .repeated })
    }

    func testBatchRowLabelsDistinguishMissingFilesFromUnavailableStorage() throws {
        let old = "v1:youtube:AAAAAAAAAAA"
        let missing = "v1:youtube:BBBBBBBBBBB"
        let offline = "v1:youtube:CCCCCCCCCCC"
        let fresh = "v1:youtube:DDDDDDDDDDD"
        var inspected: [String] = []
        let review = try ArchiveBatchReview.evaluate([old, missing, offline, fresh, missing, nil], active: []) {
            inspected.append($0)
            switch $0 {
            case old: return .existing
            case missing: return .missing
            case offline: return .storageUnavailable
            default: return .new
            }
        }
        XCTAssertEqual(review.labels, ["Verified existing — skip", "Previously downloaded — file missing",
                                       "Storage unavailable", "New", "Repeated in selection", "Ready — duplicate status unknown"])
        XCTAssertEqual(review.decisions, [.existing, .ready, .held, .ready, .repeated, .ready])
        XCTAssertEqual(review.readyCount, 3)
        XCTAssertEqual(review.actionSummary, "3 ready · 2 skipped · 1 held")
        XCTAssertEqual(review.actionSummary(forceVerified: true), "4 ready · 1 skipped · 1 held")
        XCTAssertEqual(review.decisions.filter { $0.permitsDownload(forceVerified: true) },
                       [.existing, .ready, .ready, .ready])
        XCTAssertEqual(review.guidance.count, 3)
        XCTAssertTrue(review.guidance.contains { $0.contains("Reconnect the original drive") })
        XCTAssertTrue(review.guidance.contains { $0.contains("locate it from History") })
        XCTAssertTrue(review.guidance.contains { $0.contains("can’t be checked for duplicates") })
        XCTAssertNil(review.emptyActionMessage)
        XCTAssertEqual(inspected, [old, missing, offline, fresh])
    }

    func testBatchWithNoEligibleItemsExplainsHowToProceed() throws {
        let key = "v1:youtube:AAAAAAAAAAA"
        let existing = try ArchiveBatchReview.evaluate([key, key], active: []) { _ in .existing }
        XCTAssertTrue(try XCTUnwrap(existing.emptyActionMessage).contains("Force Re-download Verified Copies"))
        let offline = try ArchiveBatchReview.evaluate([key], active: []) { _ in .storageUnavailable }
        XCTAssertTrue(try XCTUnwrap(offline.emptyActionMessage).contains("Reconnect"))
        let missing = try ArchiveBatchReview.evaluate([key], active: []) { _ in .missing }
        XCTAssertNil(missing.emptyActionMessage)
        let uncertain = try ArchiveBatchReview.evaluate([key], active: []) { _ in .needsVerification }
        XCTAssertEqual(uncertain.actionSummary, "0 ready · 0 skipped · 1 held")
        XCTAssertTrue(uncertain.guidance.contains { $0.contains("Check their files in History") })
    }

    func testBatchSeparatesDeferredChecksFromActualUncertainty() throws {
        let checked = "v1:youtube:AAAAAAAAAAA", deferred = "v1:youtube:BBBBBBBBBBB"
        let unrelated = "v1:youtube:CCCCCCCCCCC"
        let ids = [checked, deferred, deferred, unrelated]
        let review = try ArchiveBatchReview.evaluate(ids, active: []) { key in
            if key == deferred { return nil }
            return key == checked ? .needsVerification : .new
        }
        XCTAssertEqual(review.uncertain, 1)
        XCTAssertEqual(review.deferred, 1)
        XCTAssertEqual(review.decisions, [.held, .deferred, .repeated, .ready])
        XCTAssertEqual(review.actionSummary, "1 ready · 1 skipped · 2 held")
        XCTAssertTrue(review.summary.contains("Deferred checks: 1"))
        XCTAssertEqual(zip(ids, review.decisions).compactMap { id, value in value == .deferred ? id : nil }, [deferred])
    }

    func testMultiPlatformBatchDoesNotConflateSharedIDTextOrChangeCase() throws {
        let youtube = "v1:youtube:12345678901"
        let vimeo = "v1:vimeo:12345678901"
        let daily = "v1:dailymotion:kAb1Cd2Ef3"
        let distinct = "v1:dailymotion:kab1Cd2Ef3"
        let review = try ArchiveBatchReview.evaluate([youtube, vimeo, daily, distinct, vimeo, daily], active: []) { key in
            switch key {
            case vimeo: return .existing
            case daily: return .storageUnavailable
            default: return .new
            }
        }
        XCTAssertEqual(review.decisions, [.ready, .existing, .held, .ready, .repeated, .repeated])
        XCTAssertEqual(review.unknownIdentity, 0)
    }

    private let key = "v1:youtube:abcdefghijk"

    private func sql(_ db: OpaquePointer, _ statement: String) throws {
        let result = sqlite3_exec(db, statement, nil, nil, nil)
        guard result == SQLITE_OK else {
            XCTFail(String(cString: sqlite3_errmsg(db)))
            throw SharedArchiveReader.Failure.unavailable
        }
    }

    private func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "''") + "'" }

    func testSharedOutputSetRequiresEveryFileAndDoesNotGrantSingleFileRelink() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("downloads.sqlite3")
        let volume = UUID(), attempt = UUID()
        let volumes: @Sendable (URL) -> UUID? = { _ in volume }
        let destination = try TransferDestination.reserve(in: root, volumeAt: volumes)
        let media = destination.directory.appendingPathComponent("synthetic.wav")
        let sidecar = destination.directory.appendingPathComponent("synthetic.en.vtt")
        try Data([1, 2, 3]).write(to: media)
        try Data("WEBVTT\n".utf8).write(to: sidecar)
        let evidence = try XCTUnwrap(destination.captureEvidence(for: [media.path, sidecar.path]))
        let manifest = try JSONSerialization.data(withJSONObject: evidence.map {
            ["path": $0.path, "volume": volume.uuidString, "size": $0.size, "sha256": $0.sha256] as [String: Any]
        })
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        try sql(db, """
            CREATE TABLE archive_candidates_v1 (attempt_id TEXT PRIMARY KEY, media_identity TEXT, job_id TEXT, path TEXT, completed_at TEXT);
            CREATE TABLE archive_output_sets_v1 (attempt_id TEXT PRIMARY KEY, files TEXT NOT NULL);
            INSERT INTO archive_candidates_v1 VALUES ('\(attempt.uuidString.lowercased())', \(quote(key)), '\(UUID())', \(quote(media.path)), '2026-12-19T00:00:00Z');
            INSERT INTO archive_output_sets_v1 VALUES ('\(attempt.uuidString.lowercased())', \(quote(String(decoding: manifest, as: UTF8.self))));
            """)
        let reader = SharedArchiveReader(database: database)
        let entry = try XCTUnwrap(reader.historyEntry(attempt))
        let journal = TransferJournal(directory: root.appendingPathComponent("journal"), sharedArchive: reader)
        let nativeID = try await journal.begin(destination: destination, mediaIdentity: key)
        try await journal.complete(nativeID, files: [sidecar.path, media.path],
                                   fileEvidence: [evidence[1], evidence[0]], archiveAttempt: attempt)
        let nativeRecords = try await journal.recover()
        let projection = TransferHistoryWorkspace.merge(nativeRecords, with: [entry])
        XCTAssertEqual(projection.records.map(\.id), [nativeID])
        XCTAssertEqual(projection.sharedEntries[nativeID], entry, "Matching the full set should use the shared picker snapshot")
        var conflictingRecord = try XCTUnwrap(nativeRecords.first)
        conflictingRecord.fileEvidence?[0] = .init(path: sidecar.path, size: evidence[1].size,
                                                    sha256: String(repeating: "0", count: 64))
        XCTAssertNil(TransferHistoryWorkspace.merge([conflictingRecord], with: [entry]).sharedEntries[nativeID])
        XCTAssertNil(entry.candidate.original)
        XCTAssertEqual(entry.check(volumeAt: volumes).verifiedURLs, [media, sidecar])
        XCTAssertEqual(try reader.snapshots([key])[key]?.admission(force: false, volumeAt: volumes), .existing)
        try FileManager.default.removeItem(at: sidecar)
        XCTAssertEqual(try reader.snapshot(key).admission(force: true, volumeAt: volumes), .needsVerification)
        XCTAssertEqual(entry.check(volumeAt: { _ in nil }).status, .unavailable)
        let relocated = root.appendingPathComponent("Relocated", isDirectory: true)
        try FileManager.default.createDirectory(at: relocated, withIntermediateDirectories: false)
        let targets = [media, sidecar].map { relocated.appendingPathComponent($0.lastPathComponent) }
        try FileManager.default.copyItem(at: media, to: targets[0])
        XCTAssertThrowsError(try reader.relinkOutputFolder(entry, to: relocated, volumeAt: volumes))
        try Data("WEBVTT\n".utf8).write(to: targets[1])
        do {
            try await journal.relinkOutputFolder(try XCTUnwrap(nativeRecords.first), to: relocated, volumeAt: volumes)
            XCTFail("A matching shared set must not acquire a second journal-only relink")
        } catch TransferJournal.Failure.invalidTransition {}
        try await journal.relinkSharedHistory(entry, to: relocated, volumeAt: volumes)
        let linked = try XCTUnwrap(reader.historyEntry(attempt))
        XCTAssertEqual(linked.candidate.outputSet, entry.candidate.outputSet)
        XCTAssertEqual(linked.check(volumeAt: volumes).verifiedURLs, targets)
        let checked = try await journal.checkedCompletedFiles(nativeID, volumeAt: volumes)
        XCTAssertEqual(checked.verifiedURLs, targets)
        let admission = try await journal.admission(for: key, force: false, volumeAt: volumes)
        XCTAssertEqual(admission, .existing)
        let reviewed = try await journal.reviewBatch([key], volumeAt: volumes)
        XCTAssertEqual(reviewed.decisions, [.existing])
        let unchanged = try await journal.recover()
        XCTAssertEqual(unchanged, nativeRecords, "Shared relink must not create an independent native edit")
        XCTAssertEqual(try reader.snapshots([key])[key]?.admission(force: false, volumeAt: volumes), .existing)
        XCTAssertThrowsError(try reader.relinkOutputFolder(entry, to: relocated, volumeAt: volumes))
        XCTAssertEqual(try Data(contentsOf: media), Data([1, 2, 3]))
        try FileManager.default.removeItem(at: targets[1])
        try FileManager.default.removeItem(at: media)
        XCTAssertEqual(try reader.snapshot(key).admission(force: false, volumeAt: volumes), .needsVerification)
        try FileManager.default.removeItem(at: targets[0])
        XCTAssertEqual(try reader.snapshot(key).admission(force: false, volumeAt: volumes), .missing)
        try sql(db, "UPDATE archive_output_sets_v1 SET files='[]';")
        XCTAssertEqual(try reader.snapshot(key).admission(force: false, volumeAt: volumes), .needsVerification)
    }

    func testLegacySharedPrimaryCannotMaskMissingNativeSidecar() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("downloads.sqlite3")
        let volume = UUID()
        let volumes: @Sendable (URL) -> UUID? = { _ in volume }
        let journal = TransferJournal(directory: root.appendingPathComponent("journal"), sharedArchive: SharedArchiveReader(database: database))
        let destination = try TransferDestination.reserve(in: root, volumeAt: volumes)
        let media = destination.directory.appendingPathComponent("synthetic.wav")
        let sidecar = destination.directory.appendingPathComponent("synthetic.en.vtt")
        try Data([1, 2, 3]).write(to: media)
        try Data("WEBVTT\n".utf8).write(to: sidecar)
        let native = try await journal.begin(destination: destination, mediaIdentity: key)
        let files = [media.path, sidecar.path]
        let evidence = try XCTUnwrap(destination.captureEvidence(for: files))
        let attempt = UUID()
        try await journal.complete(native, files: files, fileEvidence: evidence, archiveAttempt: attempt)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        try sql(db, """
            CREATE TABLE archive_candidates_v1 (attempt_id TEXT PRIMARY KEY, media_identity TEXT, job_id TEXT, path TEXT, completed_at TEXT);
            CREATE TABLE archive_file_baselines_v1 (attempt_id TEXT PRIMARY KEY, volume_id TEXT, size INTEGER, sha256 TEXT);
            INSERT INTO archive_candidates_v1 VALUES ('\(attempt.uuidString.lowercased())', \(quote(key)), '\(native)', \(quote(media.path)), '2026-12-19T00:00:00Z');
            INSERT INTO archive_file_baselines_v1 VALUES ('\(attempt.uuidString.lowercased())', '\(volume)', 3, '\(evidence[0].sha256)');
            """)
        let before = try await journal.admission(for: key, force: false, volumeAt: volumes)
        XCTAssertEqual(before, .existing)
        try FileManager.default.removeItem(at: sidecar)
        let after = try await journal.admission(for: key, force: false, volumeAt: volumes)
        let forced = try await journal.admission(for: key, force: true, volumeAt: volumes)
        let batch = try await journal.reviewBatch([key], volumeAt: volumes)
        XCTAssertEqual(after, .needsVerification)
        XCTAssertEqual(forced, .needsVerification)
        XCTAssertEqual(batch.decisions, [.held])
        XCTAssertEqual(try Data(contentsOf: media), Data([1, 2, 3]))
        let separateAttempt = UUID()
        let other = root.appendingPathComponent("independent.wav")
        try Data(contentsOf: media).write(to: other)
        try sql(db, """
            INSERT INTO archive_candidates_v1 VALUES ('\(separateAttempt.uuidString.lowercased())', \(quote(key)), '\(UUID())', \(quote(other.path)), '2026-12-19T01:00:00Z');
            INSERT INTO archive_file_baselines_v1 VALUES ('\(separateAttempt.uuidString.lowercased())', '\(volume)', 3, '\(evidence[0].sha256)');
            """)
        let independent = try await journal.admission(for: key, force: false, volumeAt: volumes)
        XCTAssertEqual(independent, .existing)
    }

    func testArchiveCanReadExistingFileWhenSystemRejectsNoFollowOpen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("downloads.sqlite3")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        try sql(db, "CREATE TABLE jobs (id TEXT);")
        let reader = SharedArchiveReader(database: database) { path, connection, flags in
            if flags & SQLITE_OPEN_NOFOLLOW != 0 { return SQLITE_CANTOPEN }
            guard flags == SQLITE_OPEN_READONLY else { return SQLITE_MISUSE }
            return sqlite3_open_v2(path, connection, flags, nil)
        }
        XCTAssertTrue(try reader.snapshot(key).candidates.isEmpty)
        let leaf = root.appendingPathComponent("leaf.sqlite3")
        try FileManager.default.createSymbolicLink(at: leaf, withDestinationURL: database)
        let unsafe = SharedArchiveReader(database: leaf) { _, _, _ in
            XCTFail("A symlink must not reach the SQLite open")
            return SQLITE_MISUSE
        }
        XCTAssertThrowsError(try unsafe.snapshot(key))
    }

    func testArchiveResolvesParentAliasButRejectsDatabaseLeafSymlink() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let real = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = real.appendingPathComponent("downloads.sqlite3")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        try sql(db, "CREATE TABLE jobs (id TEXT);")
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        let reader = SharedArchiveReader(database: alias.appendingPathComponent("downloads.sqlite3"))
        XCTAssertTrue(try reader.snapshot(key).candidates.isEmpty)
        let leaf = root.appendingPathComponent("leaf.sqlite3")
        try FileManager.default.createSymbolicLink(at: leaf, withDestinationURL: database)
        XCTAssertThrowsError(try SharedArchiveReader(database: leaf).snapshot(key))
    }

    @MainActor
    func testHistoryKeepsNativeRecordWhenArchiveAlsoIndexesItsOutput() {
        let timestamp = Date(timeIntervalSince1970: 100)
        let native = TransferJournal.Record(id: UUID(), directory: "/native", started: timestamp,
            state: .completed, files: ["/native/song.wav"], reviewedTitle: "Reviewed native")
        let archiveCopy = SharedArchiveReader.HistoryEntry(id: UUID(), completed: timestamp,
            path: "/native/song.wav", title: "Duplicate projection", candidate: .init())
        let older = SharedArchiveReader.HistoryEntry(id: UUID(), completed: timestamp.addingTimeInterval(-20),
            path: "/fallback/movie.mp4", title: "Prior download", candidate: .init())
        let merged = TransferHistoryWorkspace.merge([native], with: [older, archiveCopy, older])
        XCTAssertEqual(merged.records.map(\.itemLabel), ["Reviewed native", "Prior download"])
        XCTAssertEqual(merged.sharedEntries, [older.id: older])
        XCTAssertFalse(merged.records[1].canRelink)
    }

    func testNativePreparationHonorsSharedIdentityLeaseBeforeAnyReservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let leases = root.appendingPathComponent(".archive-leases-v1")
        try FileManager.default.createDirectory(at: leases, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = key.utf8.map { String(format: "%02x", $0) }.joined()
        let lease = leases.appendingPathComponent(name)
        try Data().write(to: lease)
        let handle = try FileHandle(forUpdating: lease)
        defer { try? handle.close() }
        XCTAssertEqual(flock(handle.fileDescriptor, LOCK_EX | LOCK_NB), 0)
        let archive = SharedArchiveReader(database: root.appendingPathComponent("downloads.sqlite3"))
        let journal = TransferJournal(directory: root.appendingPathComponent("journal"), sharedArchive: archive)
        let result = try await journal.prepare(in: root, mediaIdentity: key, force: true)
        guard case .held(.active) = result else { return XCTFail("Force must not displace another owner") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [".archive-leases-v1"])
    }

    func testNativeAdmissionUsesFallbackRelinkAndHoldsOfflineStorage() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbPath = root.appendingPathComponent("downloads.sqlite3")
        let originalDir = root.appendingPathComponent("original")
        let linkedDir = root.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: originalDir, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: linkedDir, withIntermediateDirectories: false)
        let original = originalDir.appendingPathComponent("old.wav")
        let moved = linkedDir.appendingPathComponent("new.wav")
        let originalVolume = UUID(), linkedVolume = UUID()
        let attempt = UUID().uuidString.lowercased()
        let data = Data([1, 2, 3])
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try data.write(to: moved)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        try sql(db, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE archive_candidates_v1 (attempt_id TEXT PRIMARY KEY NOT NULL,
                media_identity TEXT NOT NULL, job_id TEXT NOT NULL, path TEXT NOT NULL, completed_at TEXT NOT NULL);
            CREATE INDEX idx_archive_candidates_v1_media ON archive_candidates_v1(media_identity);
            CREATE TABLE archive_file_baselines_v1 (attempt_id TEXT PRIMARY KEY NOT NULL, volume_id TEXT NOT NULL,
                device INTEGER NOT NULL, inode TEXT NOT NULL, size INTEGER NOT NULL, modified_ns INTEGER NOT NULL,
                changed_ns INTEGER NOT NULL, sha256 TEXT NOT NULL);
            CREATE TABLE archive_relinks_v1 (attempt_id TEXT PRIMARY KEY NOT NULL, path TEXT NOT NULL, volume_id TEXT NOT NULL,
                device INTEGER NOT NULL, inode TEXT NOT NULL, size INTEGER NOT NULL, modified_ns INTEGER NOT NULL,
                changed_ns INTEGER NOT NULL, sha256 TEXT NOT NULL);
            CREATE TABLE jobs (id TEXT PRIMARY KEY, title TEXT NOT NULL, payload TEXT NOT NULL);
            INSERT INTO jobs VALUES ('job', 'Fallback title', 'not read');
            INSERT INTO archive_candidates_v1 VALUES ('\(attempt)', \(quote(key)), 'job', \(quote(original.path)), '2026-12-19T01:00:00.123456+00:00');
            INSERT INTO archive_file_baselines_v1 VALUES ('\(attempt)', '\(originalVolume)', 0, '0', 3, 0, 0, '\(digest)');
            INSERT INTO archive_relinks_v1 VALUES ('\(attempt)', \(quote(moved.path)), '\(linkedVolume)', 0, '0', 3, 0, 0, '\(digest)');
            """)
        let archive = SharedArchiveReader(database: dbPath)
        let journal = TransferJournal(directory: root.appendingPathComponent("journal"), sharedArchive: archive)
        let volumes: @Sendable (URL) -> UUID? = { url in
            url.path == linkedDir.path ? linkedVolume : originalVolume
        }
        let defaultAdmission = try await journal.admission(for: key, force: false, volumeAt: volumes)
        let bulk = try archive.snapshots(Set((0..<4_999).map { "v1:youtube:\(String(format: "%011d", $0))" } + [key]))
        XCTAssertEqual(bulk, [key: try archive.snapshot(key)])
        let batch = try await journal.reviewBatch([key, key, "v1:youtube:BBCDEFGHIJK", nil], volumeAt: volumes)
        XCTAssertEqual(batch.existing, 1)
        XCTAssertEqual(batch.new, 1)
        XCTAssertEqual(batch.repeated, 1)
        XCTAssertEqual(batch.unknownIdentity, 1)
        let forced = try await journal.admission(for: key, force: true, volumeAt: volumes)
        let offline = try await journal.admission(for: key, force: true, volumeAt: { url in
            url.path == linkedDir.path ? nil : originalVolume
        })
        XCTAssertEqual(defaultAdmission, .existing)
        XCTAssertEqual(forced, .forced)
        XCTAssertEqual(offline, .storageUnavailable)
        let history = try await journal.recentSharedHistory()
        let entry = try XCTUnwrap(history.entries.first)
        XCTAssertEqual(entry.title, "Fallback title")
        XCTAssertEqual(entry.path, original.path)
        let checked = try await journal.checkedSharedHistoryFiles(entry, volumeAt: volumes)
        XCTAssertEqual(checked.status, .verified)
        XCTAssertEqual(checked.verifiedURLs, [moved])
        let second = linkedDir.appendingPathComponent("moved-again.wav")
        let wrong = linkedDir.appendingPathComponent("wrong.wav")
        try Data([3, 2, 1]).write(to: wrong)
        try data.write(to: second)
        do {
            try await journal.relinkSharedHistory(entry, to: wrong, volumeAt: volumes)
            XCTFail("Different bytes must not replace the recorded relink")
        } catch TransferJournal.Failure.relinkNotVerified {}
        try await journal.relinkSharedHistory(entry, to: second, volumeAt: volumes)
        let updated = try XCTUnwrap(archive.historyEntry(entry.id))
        XCTAssertEqual(updated.candidate.original, entry.candidate.original)
        XCTAssertEqual(updated.candidate.relink?.path, second.path)
        XCTAssertEqual(try Data(contentsOf: moved), data)
        XCTAssertEqual(try Data(contentsOf: second), data)
        do {
            try await journal.relinkSharedHistory(entry, to: moved, volumeAt: volumes)
            XCTFail("An old picker selection must not undo a newer relink")
        } catch TransferJournal.Failure.invalidTransition {}
        let blocked = try await journal.prepare(in: root, mediaIdentity: key, force: false, volumeAt: volumes)
        guard case .held(.existing) = blocked else { return XCTFail("A verified fallback copy must prevent reservation") }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains {
            $0.hasPrefix("MediaGrabber-")
        })
        try sql(db, "UPDATE archive_relinks_v1 SET sha256 = '\(String(repeating: "0", count: 64))';")
        XCTAssertNil(try archive.snapshot(key).candidates.first?.relink)
        do {
            _ = try await journal.checkedSharedHistoryFiles(updated, volumeAt: volumes)
            XCTFail("A stale History row must not return previously verified file URLs")
        } catch TransferJournal.Failure.invalidTransition {}
        try sql(db, "UPDATE archive_relinks_v1 SET sha256 = '\(digest)';")
        try FileManager.default.removeItem(at: moved)
        try FileManager.default.removeItem(at: second)
        let missing = try await journal.admission(for: key, force: false, volumeAt: volumes)
        XCTAssertEqual(missing, .missing)
        let unrelated = try await journal.admission(for: "v1:youtube:BBCDEFGHIJK", force: false, volumeAt: volumes)
        XCTAssertEqual(unrelated, .new)

        let destination = try TransferDestination.reserve(in: root, volumeAt: { _ in originalVolume })
        let nativeFile = destination.directory.appendingPathComponent("native.wav")
        try data.write(to: nativeFile)
        let nativeID = try await journal.begin(destination: destination, mediaIdentity: key)
        let nativeEvidence = try XCTUnwrap(destination.captureEvidence(for: [nativeFile.path]))
        let attemptID = try XCTUnwrap(UUID(uuidString: attempt))
        try await journal.complete(nativeID, files: [nativeFile.path], fileEvidence: nativeEvidence, archiveAttempt: attemptID)
        // The original fallback copy is on disconnected storage. A verified
        // native copy still counts as existing for a multi-item review.
        let nativeFolder = destination.directory.path
        let onlyNativeOnline: @Sendable (URL) -> UUID? = { folder in
            folder.path == nativeFolder ? originalVolume : nil
        }
        XCTAssertEqual(try archive.snapshot(key).admission(force: false, volumeAt: onlyNativeOnline), .storageUnavailable)
        let nativeAdmission = try await journal.admission(for: key, force: false, volumeAt: onlyNativeOnline)
        let mixedReview = try await journal.reviewBatch([key, "v1:youtube:BBCDEFGHIJK"], volumeAt: onlyNativeOnline)
        XCTAssertEqual(nativeAdmission, .existing)
        XCTAssertEqual(mixedReview.decisions, [.existing, .ready])
        XCTAssertEqual(mixedReview.unavailable, 0)

        try sql(db, "UPDATE archive_candidates_v1 SET path = \(quote(nativeFile.path)); DELETE FROM archive_relinks_v1;")
        try FileManager.default.moveItem(at: nativeFile, to: moved)
        try await journal.relink(nativeID, to: moved, volumeAt: volumes)
        let native = try await journal.recover()
        XCTAssertNil(native.first?.relink, "The journal must not create a second location authority")
        XCTAssertEqual(try archive.historyEntry(attemptID)?.candidate.relink?.path, moved.path)
        let files = try await journal.checkedCompletedFiles(nativeID, volumeAt: volumes)
        XCTAssertEqual(files.verifiedURLs, [moved])
        let shared = try archive.recentHistory().entries
        let merged = await Task.detached { TransferHistoryWorkspace.merge(native, with: shared) }.value
        XCTAssertEqual(merged.records.map(\.id), [nativeID])
        XCTAssertEqual(merged.records.first?.outputLabel, moved.lastPathComponent)
        let linkedAdmission = try await journal.admission(for: key, force: false, volumeAt: volumes)
        XCTAssertEqual(linkedAdmission, .existing)
    }

    func testLegacyMissingDatabaseIsNotCreatedAndCandidatesWithoutEvidenceAreHeld() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbPath = root.appendingPathComponent("downloads.sqlite3")
        let archive = SharedArchiveReader(database: dbPath)
        XCTAssertTrue(try archive.snapshot(key).candidates.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dbPath.path))
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        try sql(db, "CREATE TABLE jobs (id TEXT);")
        XCTAssertTrue(try archive.snapshot(key).candidates.isEmpty)
        try sql(db, "CREATE TABLE archive_candidates_v1 (attempt_id TEXT, media_identity TEXT, path TEXT);")
        for i in 0..<5 {
            try sql(db, "INSERT INTO archive_candidates_v1 VALUES ('\(i)', \(quote(key)), '/unused.wav');")
        }
        let snapshot = try archive.snapshot(key)
        XCTAssertTrue(snapshot.truncated)
        XCTAssertEqual(snapshot.candidates.count, 4)
        XCTAssertEqual(snapshot.admission(force: true, volumeAt: { _ in nil }), .needsVerification)
    }

    func testOlderFallbackJobsAreVisibleButNeverProvideArchiveEvidence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("downloads.sqlite3")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        let older = UUID().uuidString.lowercased()
        try sql(db, """
            CREATE TABLE jobs(id TEXT PRIMARY KEY,status TEXT,title TEXT,output_file TEXT,updated_at TEXT,payload TEXT);
            INSERT INTO jobs VALUES ('\(older)','Completed with warnings','Prior item','/archive/old.mp4',
                '2025-06-02T01:02:03+00:00','not valid JSON');
            INSERT INTO jobs VALUES ('\(UUID())','Paused','Partial','/archive/paused.mp4',
                '2025-06-01T01:02:03+00:00','not read');
            INSERT INTO jobs VALUES ('\(UUID())','Completed','Temporary','/archive/out.part',
                '2025-06-01T01:02:03+00:00','not read');
            """)
        let archive = SharedArchiveReader(database: path)
        let recent = try archive.recentHistory()
        XCTAssertEqual(recent.entries.count, 1)
        let entry = try XCTUnwrap(recent.entries.first)
        XCTAssertTrue(entry.legacy)
        XCTAssertEqual(entry.id.uuidString.lowercased(), older)
        XCTAssertEqual(entry.title, "Prior item")
        XCTAssertNil(entry.candidate.original)
        XCTAssertNil(try archive.historyEntry(entry.id))
        XCTAssertTrue(try archive.snapshot(key).candidates.isEmpty)
    }
}
