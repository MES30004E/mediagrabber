import Foundation
import XCTest
@testable import MediaGrabber

final class TransferJournalTests: XCTestCase {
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
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        XCTAssertTrue(recovered.allSatisfy { $0.files.isEmpty })
        await journal.stopTracking(id)
        let stopped = try await journal.recover()
        XCTAssertEqual(stopped.map(\.state), [.interrupted])
    }
}
