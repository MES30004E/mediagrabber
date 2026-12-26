import Foundation
import XCTest
@testable import MediaGrabber

final class LibraryStoreTests: XCTestCase {
    @MainActor
    func testLargeManualImportMergesTheLatestSavedCatalogWithoutTouchingMedia() async throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        let second = LibraryStore(file: file)
        let alreadySaved = URL(fileURLWithPath: "/unmounted-fixture/existing.wav")
        XCTAssertEqual(second.add([alreadySaved]), [alreadySaved])
        let batch = (0..<5_000).map { URL(fileURLWithPath: "/unmounted-fixture/clip \($0).mp4") }
        let imported = await store.importSelected(batch + [alreadySaved])
        XCTAssertEqual(imported?.added, batch.count)
        XCTAssertEqual(imported?.alreadyListed, 1)
        XCTAssertFalse(store.importing)
        XCTAssertEqual(store.catalog.entries.map(\.id), [alreadySaved] + batch)
        XCTAssertEqual(try file.load().entries.map(\.id), [alreadySaved] + batch)
    }

    func testBatchImportCountsOnlyNewReferencesAndPreservesTheSavedOrder() throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        let first = URL(fileURLWithPath: "/unmounted-fixture/first.wav")
        let alias = URL(fileURLWithPath: "/unmounted-fixture/folder/../first.wav")
        let second = URL(fileURLWithPath: "/unmounted-fixture/second.mp4")
        let invalid = try XCTUnwrap(URL(string: "https://example.test/not-local.mp4"))
        XCTAssertEqual(store.add([first]), [first])
        let result = try XCTUnwrap(store.addReporting([alias, second, second, invalid]))
        XCTAssertEqual(result, .init(accepted: [first, second, second], added: 1, alreadyListed: 2, unsupported: 1))
        XCTAssertEqual(try file.load().entries.map(\.id), [first, second])
    }

    @MainActor
    func testConvertedCopyCanBeAddedOnceWithoutChangingTheFile() throws {
        let file = try fixture()
        let root = file.url.deletingLastPathComponent()
        let output = root.appendingPathComponent("Generated - Converted.mp4")
        let store = LibraryStore(file: file)
        let secondWindow = LibraryStore(file: file)
        XCTAssertEqual(ConversionLibraryImport.run(output, to: store), .unavailable)
        XCTAssertTrue(store.catalog.entries.isEmpty)
        let bytes = Data([1, 2, 3])
        try bytes.write(to: output)
        XCTAssertEqual(ConversionLibraryImport.run(output, to: store), .added)
        XCTAssertEqual(ConversionLibraryImport.run(output, to: secondWindow), .alreadyListed)
        XCTAssertEqual(ConversionLibraryImport.run(output, to: store), .alreadyListed)
        XCTAssertEqual(try file.load().entries.map(\.url), [output])
        XCTAssertEqual(try Data(contentsOf: output), bytes)
    }

    @MainActor
    func testRemoveReferencePreservesFileAndConcurrentLibraryAdditions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = LibraryFile(url: root.appendingPathComponent("catalog.json"))
        let removed = root.appendingPathComponent("original.wav")
        let retained = root.appendingPathComponent("other.wav")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: removed)
        let first = LibraryStore(file: file)
        XCTAssertEqual(first.add([removed]), [removed])
        let second = LibraryStore(file: file)
        XCTAssertEqual(second.add([retained]), [retained])
        XCTAssertTrue(first.removeReference(removed))
        XCTAssertEqual(try Data(contentsOf: removed), bytes)
        XCTAssertEqual(try file.load().entries.map(\.id), [retained])
        XCTAssertFalse(second.removeReference(removed))
        XCTAssertEqual(try file.load().entries.map(\.id), [retained])
    }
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

    func testInitializationOnlyInjectsPreviewFixtureIntoInMemoryCatalog() throws {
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

    func testSecondStoreMergesImportsAndStaleRelinkCannotUndoLatestLocation() throws {
        let file = try fixture()
        let first = LibraryStore(file: file)
        let second = LibraryStore(file: file)
        let original = URL(fileURLWithPath: "/fixture/original.mp4")
        let extra = URL(fileURLWithPath: "/fixture/extra.wav")
        let moved = URL(fileURLWithPath: "/fixture/moved.mp4")
        let stale = URL(fileURLWithPath: "/fixture/stale.mp4")
        XCTAssertEqual(first.add([original]), [original])
        XCTAssertEqual(second.add([extra]), [extra])
        XCTAssertEqual(try file.load().entries.map(\.url), [original, extra])
        XCTAssertTrue(first.replaceReference(original, with: moved))
        XCTAssertFalse(second.replaceReference(original, with: stale))
        XCTAssertEqual(second.catalog.entries.map(\.url), [moved, extra])
        XCTAssertEqual(try file.load().entries.map(\.url), [moved, extra])
    }

    func testBusyWriterReturnsWithoutPublishingOrBlocking() throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        let candidate = URL(fileURLWithPath: "/fixture/audio.wav")
        _ = try file.update { _ in
            XCTAssertTrue(store.add([candidate]).isEmpty)
            XCTAssertTrue(store.catalog.entries.isEmpty)
            XCTAssertNotNil(store.message)
            return ((), false)
        }
        XCTAssertEqual(store.add([candidate]), [candidate])
    }

    func testCatalogDoesNotFollowSymlinkOrLoadDuplicateReferences() throws {
        let file = try fixture()
        let other = file.url.deletingLastPathComponent().appendingPathComponent("untouched.json")
        let data = Data(#"{"version":1,"urls":[]}"#.utf8)
        try data.write(to: other)
        try FileManager.default.createSymbolicLink(at: file.url, withDestinationURL: other)
        XCTAssertThrowsError(try file.load())
        XCTAssertTrue(LibraryStore(file: file).add([URL(fileURLWithPath: "/fixture/audio.wav")]).isEmpty)
        XCTAssertEqual(try Data(contentsOf: other), data)
        try FileManager.default.removeItem(at: file.url)
        try Data(#"{"version":1,"urls":["file:///fixture/movie.mp4","file:///fixture/movie.mp4"]}"#.utf8)
            .write(to: file.url)
        XCTAssertThrowsError(try file.load())
    }

    @MainActor
    func testHistoryImportRechecksBytesAndDoesNotImportVerifiedSubtitleSidecar() async throws {
        let file = try fixture()
        let root = file.url.deletingLastPathComponent()
        let journal = TransferJournal(directory: root.appendingPathComponent("journal"))
        let destination = try TransferDestination.reserve(in: root)
        let audio = destination.directory.appendingPathComponent("clip.wav")
        let subtitle = destination.directory.appendingPathComponent("clip.vtt")
        try Data([1]).write(to: audio)
        try Data([2]).write(to: subtitle)
        let paths = [audio.path, subtitle.path]
        let id = try await journal.begin(destination: destination)
        let evidence = try XCTUnwrap(destination.captureEvidence(for: paths))
        try await journal.complete(id, files: paths, fileEvidence: evidence)
        let library = LibraryStore(file: file)
        let result = try await HistoryLibraryImport.run(id, journal: journal, library: library)
        XCTAssertEqual(result, .added([audio]))
        XCTAssertEqual(try file.load().entries.map(\.url), [audio])
        XCTAssertEqual(try Data(contentsOf: subtitle), Data([2]))
        try Data([3]).write(to: audio)
        let empty = LibraryStore(file: nil)
        let changed = try await HistoryLibraryImport.run(id, journal: journal, library: empty)
        XCTAssertEqual(changed, .unavailable(.unverified))
        XCTAssertTrue(empty.catalog.entries.isEmpty)
    }
}
