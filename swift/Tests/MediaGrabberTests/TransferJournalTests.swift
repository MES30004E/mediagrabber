import Foundation
import XCTest
@testable import MediaGrabber

final class TransferJournalTests: XCTestCase {
    func testRecoverySearchUsesReadableStatusesAndOutputPaths() {
        let complete = TransferJournal.Record(id: UUID(), directory: "/fixture/attempt",
            started: Date(), state: .completed, files: ["/fixture/attempt/short film.mp4"])
        let interrupted = TransferJournal.Record(id: UUID(), directory: "/fixture/offline",
            started: Date(), state: .interrupted, files: [])
        XCTAssertEqual(complete.outputLabel, "short film.mp4")
        XCTAssertEqual(interrupted.outputLabel, "offline")
        XCTAssertEqual(TransferJournal.Record.matching([complete, interrupted], query: " INTERRUPTED "), [interrupted])
        XCTAssertEqual(TransferJournal.Record.matching([complete, interrupted], query: "film"), [complete])
        XCTAssertEqual(TransferJournal.Record.matching([complete, interrupted], query: " "), [complete, interrupted])
    }

    func testNewOwnerReportsInterruptedWithoutReplayingOrDeletingFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = try TransferDestination.reserve(in: root)
        let path = root.appendingPathComponent("journal")
        let journal = TransferJournal(directory: path)
        let initial = try await journal.recover()
        XCTAssertTrue(initial.isEmpty)
        let id = try await journal.begin(destination: destination)
        let owned = try await journal.recover()
        XCTAssertEqual(owned.map(\.state), [.pending])
        let output = destination.directory.appendingPathComponent("retained.part")
        try Data([1]).write(to: output)
        let reopened = TransferJournal(directory: path)
        let recovered = try await reopened.recover()
        XCTAssertEqual(recovered.map(\.id), [id])
        XCTAssertEqual(recovered.map(\.state), [.interrupted])
        XCTAssertEqual(recovered.first?.volumeID, destination.volumeID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        XCTAssertTrue(recovered.allSatisfy { $0.files.isEmpty })
        await journal.stopTracking(id)
        let stopped = try await journal.recover()
        XCTAssertEqual(stopped.map(\.state), [.interrupted])
    }
}
