import Foundation
import XCTest
@testable import MediaGrabber

final class BundledWorkerTests: XCTestCase {
    func testOnlyDirectExecutableInAuxiliaryDirectoryIsSelected() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let worker = root.appendingPathComponent("MediaGrabberWorker")
        XCTAssertNil(BundledWorker.configuration(auxiliaryDirectory: root, state: root))
        let other = root.appendingPathComponent("unrelated")
        try Data().write(to: other)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: other.path)
        try FileManager.default.createSymbolicLink(at: worker, withDestinationURL: other)
        XCTAssertNil(BundledWorker.configuration(auxiliaryDirectory: root, state: root))
        try FileManager.default.removeItem(at: worker)
        try Data().write(to: worker)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: worker.path)
        XCTAssertNil(BundledWorker.configuration(auxiliaryDirectory: root, state: root))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: worker.path)
        let config = try XCTUnwrap(BundledWorker.configuration(auxiliaryDirectory: root, state: root))
        XCTAssertEqual(config.executable, worker)
        XCTAssertEqual(config.arguments, [])
        XCTAssertEqual(config.workingDirectory, root)
        XCTAssertNil(config.environment?["PYTHONPATH"])
        XCTAssertNil(config.environment?["MEDIAGRABBER_SHARED_ARCHIVE"])
        let archive = root.appendingPathComponent("fallback/downloads.sqlite3")
        let shared = try XCTUnwrap(BundledWorker.configuration(auxiliaryDirectory: root, state: root, sharedArchive: archive))
        XCTAssertEqual(shared.environment?["MEDIAGRABBER_SHARED_ARCHIVE"], archive.path)
        XCTAssertEqual(shared.environment?["MORGAN_DATA_DIR"], root.appendingPathComponent("data").path)
    }
}
