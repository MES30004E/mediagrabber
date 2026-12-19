import Foundation
import XCTest
@testable import MediaGrabber

final class LibraryStoreTests: XCTestCase {
    private func fixture() throws -> LibraryFile {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return LibraryFile(url: directory.appendingPathComponent("catalog.json"))
    }

    func testCatalogRoundTripsWithoutCheckingImportedMediaPaths() throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        XCTAssertNil(store.message)
        let items = [URL(fileURLWithPath: "/unmounted-fixture/video.mp4"),
                     URL(fileURLWithPath: "/unmounted-fixture/audio.wav")]
        XCTAssertEqual(store.add(items), items)
        XCTAssertEqual(try file.load().entries.map(\.url), items)
        XCTAssertEqual(LibraryStore(file: file).catalog.entries.map(\.url), items)
    }

    func testFirstLaunchDoesNotCreateCatalogOrParentUntilAnImportIsSaved() throws {
        let root = try fixture()
        let nested = LibraryFile(url: root.url.deletingLastPathComponent()
            .appendingPathComponent("new-support").appendingPathComponent("catalog.json"))
        let store = LibraryStore(file: nested)
        XCTAssertNil(store.message)
        XCTAssertTrue(store.catalog.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: nested.url.deletingLastPathComponent().path))
    }

    func testSmokeFixtureNeverEntersAnOnDiskCatalog() throws {
        let file = try fixture()
        let candidate = URL(fileURLWithPath: "/fixture/synthetic.wav")
        XCTAssertEqual(LibraryStore(file: nil, previewFixture: candidate).catalog.entries.map(\.url), [candidate])
        XCTAssertTrue(LibraryStore(file: file, previewFixture: candidate).catalog.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
    }

    func testUnreadableDocumentIsNeverClobbered() throws {
        let file = try fixture()
        let bytes = Data(#"{"version":2,"urls":[]}"#.utf8)
        try bytes.write(to: file.url)
        let store = LibraryStore(file: file)
        XCTAssertNotNil(store.message)
        XCTAssertTrue(store.add([URL(fileURLWithPath: "/fixture/audio.wav")]).isEmpty)
        XCTAssertEqual(try Data(contentsOf: file.url), bytes)
    }

    func testWriteFailureDoesNotPublishUnsavedImport() throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        try FileManager.default.createDirectory(at: file.url, withIntermediateDirectories: false)
        XCTAssertTrue(store.add([URL(fileURLWithPath: "/fixture/audio.wav")]).isEmpty)
        XCTAssertTrue(store.catalog.entries.isEmpty)
        XCTAssertNotNil(store.message)
    }

    func testRemoteReferenceInSavedFileIsRejected() throws {
        let file = try fixture()
        try Data(#"{"version":1,"urls":["https://example.test/remote.mp4"]}"#.utf8).write(to: file.url)
        XCTAssertThrowsError(try file.load())
    }

    func testReplacementPersistsInOriginalOrderAndRefusesExistingEntry() throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        let original = URL(fileURLWithPath: "/fixture/missing.mp4")
        let other = URL(fileURLWithPath: "/fixture/other.mp4")
        let moved = URL(fileURLWithPath: "/fixture/moved.mp4")
        XCTAssertEqual(store.add([original, other]), [original, other])
        XCTAssertFalse(store.replaceReference(original, with: other))
        XCTAssertTrue(store.replaceReference(original, with: moved))
        XCTAssertEqual(try file.load().entries.map(\.url), [moved, other])
        XCTAssertFalse(store.replaceReference(original, with: other))
        XCTAssertEqual(store.catalog.entries.map(\.url), [moved, other])
    }

    func testFailedReplacementWriteDoesNotChangeCatalog() throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        let original = URL(fileURLWithPath: "/fixture/missing.mp4")
        XCTAssertEqual(store.add([original]), [original])
        try FileManager.default.removeItem(at: file.url)
        try FileManager.default.createDirectory(at: file.url, withIntermediateDirectories: false)
        XCTAssertFalse(store.replaceReference(original, with: URL(fileURLWithPath: "/fixture/moved.mp4")))
        XCTAssertEqual(store.catalog.entries.map(\.url), [original])
        XCTAssertNotNil(store.message)
    }
}
