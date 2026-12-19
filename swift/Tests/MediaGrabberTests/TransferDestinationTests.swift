import Foundation
import XCTest
@testable import MediaGrabber

final class TransferDestinationTests: XCTestCase {
    private func parent() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func testExistingAttemptIsNeverReusedAndAnotherAttemptIsASibling() throws {
        let root = try parent()
        let id = UUID()
        let first = try TransferDestination.reserve(in: root, attempt: id)
        XCTAssertThrowsError(try TransferDestination.reserve(in: root, attempt: id))
        let other = try TransferDestination.reserve(in: root)
        XCTAssertEqual(first.directory.deletingLastPathComponent(), other.directory.deletingLastPathComponent())
        XCTAssertNotEqual(first.directory, other.directory)
    }

    func testMissingParentIsNotCreated() throws {
        let root = try parent()
        let missing = root.appendingPathComponent("unmounted")
        XCTAssertThrowsError(try TransferDestination.reserve(in: missing))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testOutputMustBeNonemptyRegularFileInOwnedAttempt() throws {
        let root = try parent()
        let attempt = try TransferDestination.reserve(in: root)
        try attempt.validateEmpty()
        let outside = root.appendingPathComponent("outside.mp4")
        try Data([1]).write(to: outside)
        let file = attempt.directory.appendingPathComponent("inside.mp4")
        try Data().write(to: file)
        XCTAssertThrowsError(try attempt.validateEmpty())
        XCTAssertThrowsError(try attempt.validateOutputs([outside.path]))
        XCTAssertThrowsError(try attempt.validateOutputs([file.path]))
        try Data([2]).write(to: file)
        try attempt.validateOutputs([file.path])
        let link = attempt.directory.appendingPathComponent("link.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertThrowsError(try attempt.validateOutputs([link.path]))
        XCTAssertEqual(try Data(contentsOf: outside), Data([1]))
    }

    func testReplacedDirectoryDoesNotInheritReservation() throws {
        let root = try parent()
        let attempt = try TransferDestination.reserve(in: root)
        try FileManager.default.moveItem(at: attempt.directory, to: root.appendingPathComponent("original"))
        try FileManager.default.createDirectory(at: attempt.directory, withIntermediateDirectories: false)
        XCTAssertThrowsError(try attempt.validateEmpty())
    }

    func testRenamedParentDoesNotLetReplacementDirectoryInheritReservation() throws {
        let root = try parent()
        let selected = root.appendingPathComponent("selected")
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        let id = UUID()
        let attempt = try TransferDestination.reserve(in: selected, attempt: id)
        let original = root.appendingPathComponent("original")
        try FileManager.default.moveItem(at: selected, to: original)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        _ = try TransferDestination.reserve(in: selected, attempt: id)
        XCTAssertThrowsError(try attempt.validateEmpty())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: original.path).count, 1)
    }
}
