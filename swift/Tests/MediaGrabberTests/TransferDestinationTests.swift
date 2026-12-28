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

    func testSavedDefaultFolderRestoresTheSameFolderWithoutCreatingAnAttempt() throws {
        let root = try parent()
        let volume = UUID()
        let selected = try TransferDestination.DefaultFolder.select(root, volumeAt: { _ in volume })
        let restored = try XCTUnwrap(TransferDestination.DefaultFolder.restore(selected.savedData()))
        let (url, _) = try restored.recheck(volumeAt: { _ in volume })
        XCTAssertEqual(url.path, root.resolvingSymlinksInPath().path)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testSavedDefaultFolderRefusesADifferentVolumeAndSamePathReplacement() throws {
        let root = try parent()
        let selected = root.appendingPathComponent("chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        let volume = UUID(), other = UUID()
        let saved = try TransferDestination.DefaultFolder.select(selected, volumeAt: { _ in volume })
        XCTAssertThrowsError(try saved.recheck(volumeAt: { _ in other })) {
            guard case TransferDestination.Failure.storageUnavailable = $0 else { return XCTFail("\($0)") }
        }
        try FileManager.default.moveItem(at: selected, to: root.appendingPathComponent("original"))
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        XCTAssertThrowsError(try saved.recheck(volumeAt: { _ in volume })) {
            guard case TransferDestination.Failure.replaced = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: selected.path), [])
    }

    func testCorruptDefaultFolderPreferenceCannotSupplyAPath() {
        XCTAssertNil(TransferDestination.DefaultFolder.restore(Data()))
        XCTAssertNil(TransferDestination.DefaultFolder.restore(Data("{\"path\":\"/tmp\"}".utf8)))
        XCTAssertNil(TransferDestination.DefaultFolder.restore(Data(repeating: 32, count: 65_537)))
    }

    func testConfirmedParentRefusesReplacementBetweenBatchItems() throws {
        let root = try parent()
        let selected = root.appendingPathComponent("selected", isDirectory: true)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        let volume = UUID()
        let available: @Sendable (URL) -> UUID? = { _ in volume }
        let confirmed = try TransferDestination.confirmParent(selected, volumeAt: available)
        let first = try TransferDestination.reserve(in: selected, volumeAt: available, confirmedParent: confirmed)
        try Data([7]).write(to: first.directory.appendingPathComponent("fixture.mp4"))
        let moved = root.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.moveItem(at: selected, to: moved)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)

        XCTAssertThrowsError(try TransferDestination.reserve(in: selected, volumeAt: available, confirmedParent: confirmed)) {
            guard case TransferDestination.Failure.replaced = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: selected.path).isEmpty)
        let oldFile = moved.appendingPathComponent(first.directory.lastPathComponent).appendingPathComponent("fixture.mp4")
        XCTAssertEqual(try Data(contentsOf: oldFile), Data([7]))
    }

    func testConfirmedParentRefusesDifferentVolumeBeforeCreatingAttempt() throws {
        let root = try parent()
        let firstVolume = UUID(), differentVolume = UUID()
        let confirmed = try TransferDestination.confirmParent(root, volumeAt: { _ in firstVolume })
        XCTAssertThrowsError(try TransferDestination.reserve(in: root, volumeAt: { _ in differentVolume },
                                                             confirmedParent: confirmed)) {
            guard case TransferDestination.Failure.storageUnavailable = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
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
        XCTAssertThrowsError(try attempt.validateOutputs([file.path, file.path]))
        XCTAssertThrowsError(try attempt.validateOutputs([attempt.directory.path + "/./inside.mp4"]))
        XCTAssertThrowsError(try attempt.validateOutputs([file.path + "\0other"]))
        let alias = root.appendingPathComponent("attempt-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: attempt.directory)
        XCTAssertThrowsError(try attempt.validateOutputs([alias.appendingPathComponent("inside.mp4").path]))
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
        let impostor = attempt.directory.appendingPathComponent("file")
        try Data([7]).write(to: impostor)
        XCTAssertThrowsError(try attempt.validateOutputs([impostor.path]))
        XCTAssertEqual(try Data(contentsOf: impostor), Data([7]))
        XCTAssertNil(attempt.captureEvidence(for: [attempt.directory.appendingPathComponent("file").path]))
    }

    func testEvidenceReadsOwnedBytesAndRefusesOutOfBudgetOrAliasedPaths() throws {
        let root = try parent()
        let attempt = try TransferDestination.reserve(in: root)
        let inside = attempt.directory.appendingPathComponent("inside.mp4")
        try Data("abc".utf8).write(to: inside)
        let evidence = try XCTUnwrap(attempt.captureEvidence(for: [inside.path], byteBudget: 3))
        XCTAssertEqual(evidence, [.init(path: inside.path, size: 3,
            sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")])
        XCTAssertNil(attempt.captureEvidence(for: [inside.path], byteBudget: 2))
        let link = attempt.directory.appendingPathComponent("alias.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: inside)
        XCTAssertNil(attempt.captureEvidence(for: [link.path]))
        XCTAssertNil(attempt.captureEvidence(for: [inside.path, inside.path]))
        XCTAssertNil(attempt.captureEvidence(for: [root.appendingPathComponent("inside.mp4").path]))
        XCTAssertEqual(try Data(contentsOf: inside), Data("abc".utf8))
    }

    func testArchiveDoesNotTreatPartialLossOrSymlinkAsMissing() throws {
        let root = try parent()
        let volume = UUID()
        let available: @Sendable (URL) -> UUID? = { _ in volume }
        let attempt = try TransferDestination.reserve(in: root, volumeAt: available)
        let video = attempt.directory.appendingPathComponent("video.mp4")
        let subtitle = attempt.directory.appendingPathComponent("subtitle.vtt")
        try Data([1]).write(to: video)
        try Data([2]).write(to: subtitle)
        let files = [video.path, subtitle.path]
        let evidence = try XCTUnwrap(attempt.captureEvidence(for: files))
        func check() -> TransferDestination.ArchiveEvidence {
            TransferDestination.recheckArchive(directory: attempt.directory.path, volumeID: volume,
                files: files, evidence: evidence, volumeAt: available)
        }
        XCTAssertEqual(check(), .verified)
        try FileManager.default.removeItem(at: subtitle)
        XCTAssertEqual(check(), .unverified)
        try FileManager.default.createSymbolicLink(at: subtitle, withDestinationURL: video)
        XCTAssertEqual(check(), .unverified)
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

    func testUnknownVolumeDoesNotCreateAttemptDirectory() throws {
        let root = try parent()
        XCTAssertThrowsError(try TransferDestination.reserve(in: root, volumeAt: { _ in nil })) {
            guard case TransferDestination.Failure.storageUnavailable = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testVolumeMismatchHoldsEvenWhenAttemptInodeDidNotChange() throws {
        final class Volume: @unchecked Sendable {
            private let lock = NSLock()
            private var id = UUID()
            func current() -> UUID {
                lock.lock(); defer { lock.unlock() }
                return id
            }
            func replace() {
                lock.lock(); defer { lock.unlock() }
                id = UUID()
            }
        }
        let volume = Volume()
        let root = try parent()
        let attempt = try TransferDestination.reserve(in: root, volumeAt: { _ in volume.current() })
        try attempt.validateEmpty()
        volume.replace()
        XCTAssertThrowsError(try attempt.validateEmpty()) {
            guard case TransferDestination.Failure.storageUnavailable = $0 else { return XCTFail("\($0)") }
        }
    }
}
