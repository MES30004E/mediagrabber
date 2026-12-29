import Darwin
import Dispatch
import Foundation
import XCTest
@testable import MediaGrabber

final class LibraryStoreTests: XCTestCase {
    @MainActor
    func testCatalogEditsRunOffMainAndPublishTheSavedSnapshot() async throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        let clip = URL(fileURLWithPath: "/unmounted-fixture/clip.wav")
        let saved = await store.update(failureMessage: "Couldn’t save") { catalog in
            XCTAssertFalse(Thread.isMainThread, "Reloading and saving the catalog must not block the window")
            return (catalog.add([clip]), true)
        }
        XCTAssertEqual(saved, [clip])
        XCTAssertEqual(store.catalog.entries.map(\.url), [clip])
        XCTAssertEqual(try file.load().entries.map(\.url), [clip])
        XCTAssertFalse(store.saving)
    }

    @MainActor
    func testInFlightSaveRejectsOverlapAndPublishesAfterItsCallerCancels() async throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        let original = URL(fileURLWithPath: "/unmounted-fixture/clip.wav")
        let other = URL(fileURLWithPath: "/unmounted-fixture/other.wav")
        let release = DispatchSemaphore(value: 0)
        let (started, ready) = AsyncStream<Void>.makeStream()
        let first = Task<[URL]?, Never> { @MainActor in
            defer { ready.finish() }
            return await store.update(failureMessage: "Couldn’t save") { catalog -> ([URL], Bool) in
                ready.yield(())
                ready.finish()
                guard release.wait(timeout: .now() + .seconds(5)) == .success else { return ([], false) }
                return (catalog.add([original]), true)
            }
        }
        var starts = started.makeAsyncIterator()
        guard await starts.next() != nil else {
            return XCTFail("The catalog transaction never started")
        }
        XCTAssertTrue(store.saving)
        let overlapping = await store.importSelected([other])
        XCTAssertNil(overlapping)
        first.cancel()
        release.signal()
        let accepted = await first.value
        XCTAssertEqual(accepted, [original])
        XCTAssertFalse(store.saving)
        XCTAssertEqual(store.catalog.entries.map(\.url), [original])
        XCTAssertEqual(try file.load().entries.map(\.url), [original])
    }

    @MainActor
    func testLargeManualImportMergesTheLatestSavedCatalogWithoutTouchingMedia() async throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        let second = LibraryStore(file: file)
        let alreadySaved = URL(fileURLWithPath: "/unmounted-fixture/existing.wav")
        let seeded = await second.importSelected([alreadySaved])
        XCTAssertEqual(seeded?.accepted, [alreadySaved])
        let batch = (0..<5_000).map { URL(fileURLWithPath: "/unmounted-fixture/clip \($0).mp4") }
        let imported = await store.importSelected(batch + [alreadySaved])
        XCTAssertEqual(imported?.added, batch.count)
        XCTAssertEqual(imported?.alreadyListed, 1)
        XCTAssertFalse(store.saving)
        XCTAssertEqual(store.catalog.entries.map(\.id), [alreadySaved] + batch)
        XCTAssertEqual(try file.load().entries.map(\.id), [alreadySaved] + batch)
    }

    @MainActor
    func testBatchImportCountsOnlyNewReferencesAndPreservesTheSavedOrder() async throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        let first = URL(fileURLWithPath: "/unmounted-fixture/first.wav")
        let alias = URL(fileURLWithPath: "/unmounted-fixture/folder/../first.wav")
        let second = URL(fileURLWithPath: "/unmounted-fixture/second.mp4")
        let invalid = try XCTUnwrap(URL(string: "https://example.test/not-local.mp4"))
        let seeded = await store.importSelected([first])
        XCTAssertEqual(seeded?.accepted, [first])
        let imported = await store.importSelected([alias, second, second, invalid])
        let result = try XCTUnwrap(imported)
        XCTAssertEqual(result, .init(accepted: [first, second, second], added: 1, alreadyListed: 2, unsupported: 1))
        XCTAssertEqual(try file.load().entries.map(\.id), [first, second])
    }

    @MainActor
    func testConvertedCopyCanBeAddedOnceWithoutChangingTheFile() async throws {
        let file = try fixture()
        let root = file.url.deletingLastPathComponent()
        let output = root.appendingPathComponent("Generated - Converted.mp4")
        let store = LibraryStore(file: file)
        let secondWindow = LibraryStore(file: file)
        let missing = await ConversionLibraryImport.run(output, to: store)
        XCTAssertEqual(missing, .unavailable)
        XCTAssertTrue(store.catalog.entries.isEmpty)
        let bytes = Data([1, 2, 3])
        try bytes.write(to: output)
        let first = await ConversionLibraryImport.run(output, to: store)
        let other = await ConversionLibraryImport.run(output, to: secondWindow)
        let repeated = await ConversionLibraryImport.run(output, to: store)
        XCTAssertEqual(first, .added)
        XCTAssertEqual(other, .alreadyListed)
        XCTAssertEqual(repeated, .alreadyListed)
        XCTAssertEqual(try file.load().entries.map(\.url), [output])
        XCTAssertEqual(try Data(contentsOf: output), bytes)
    }

    @MainActor
    func testRemoveReferencePreservesFileAndConcurrentLibraryAdditions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = LibraryFile(url: root.appendingPathComponent("catalog.json"))
        let removed = root.appendingPathComponent("original.wav")
        let retained = root.appendingPathComponent("other.wav")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: removed)
        let first = LibraryStore(file: file)
        let imported = await first.importSelected([removed])
        XCTAssertEqual(imported?.accepted, [removed])
        let second = LibraryStore(file: file)
        let laterImport = await second.importSelected([retained])
        XCTAssertEqual(laterImport?.accepted, [retained])
        let didRemove = await first.removeReference(removed)
        XCTAssertTrue(didRemove)
        XCTAssertEqual(try Data(contentsOf: removed), bytes)
        XCTAssertEqual(try file.load().entries.map(\.id), [retained])
        let alreadyGone = await second.removeReference(removed)
        XCTAssertFalse(alreadyGone)
        XCTAssertEqual(try file.load().entries.map(\.id), [retained])
    }

    @MainActor
    func testBulkRemovalPreservesFilesAndAnotherWritersChanges() async throws {
        let file = try fixture()
        let root = file.url.deletingLastPathComponent()
        let a = root.appendingPathComponent("a.wav"), b = root.appendingPathComponent("b.wav")
        let moved = root.appendingPathComponent("relinked.wav"), added = root.appendingPathComponent("added.wav")
        let c = root.appendingPathComponent("c.wav")
        let bytes = Data([4, 5, 6])
        try bytes.write(to: a)
        try bytes.write(to: b)
        let first = LibraryStore(file: file)
        _ = await first.importSelected([a, b, c])
        let second = LibraryStore(file: file)
        let didRelink = await second.replaceReference(b, with: moved)
        XCTAssertTrue(didRelink)
        _ = await second.importSelected([added])
        let removed = await first.removeReferences([a, b, c])
        XCTAssertEqual(removed, [a, c])
        XCTAssertEqual(try file.load().entries.map(\.url), [moved, added])
        XCTAssertEqual(try Data(contentsOf: a), bytes)
        XCTAssertEqual(try Data(contentsOf: b), bytes)
    }

    private func fixture() throws -> LibraryFile {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return LibraryFile(url: directory.appendingPathComponent("catalog.json"))
    }

    @MainActor
    func testCatalogRoundTripsWithoutCheckingImportedMediaPaths() async throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        XCTAssertNil(store.message)
        let items = [URL(fileURLWithPath: "/unmounted-fixture/video.mp4"),
                     URL(fileURLWithPath: "/unmounted-fixture/audio.wav")]
        let imported = await store.importSelected(items)
        XCTAssertEqual(imported?.accepted, items)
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

    @MainActor
    func testUnreadableDocumentIsNeverClobbered() async throws {
        let file = try fixture()
        let bytes = Data(#"{"version":2,"urls":[]}"#.utf8)
        try bytes.write(to: file.url)
        let store = LibraryStore(file: file)
        XCTAssertNotNil(store.message)
        let imported = await store.importSelected([URL(fileURLWithPath: "/fixture/audio.wav")])
        XCTAssertNil(imported)
        XCTAssertEqual(try Data(contentsOf: file.url), bytes)
    }

    @MainActor
    func testWriteFailureDoesNotPublishUnsavedImport() async throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        try FileManager.default.createDirectory(at: file.url, withIntermediateDirectories: false)
        let imported = await store.importSelected([URL(fileURLWithPath: "/fixture/audio.wav")])
        XCTAssertNil(imported)
        XCTAssertTrue(store.catalog.entries.isEmpty)
        XCTAssertNotNil(store.message)
    }

    func testRemoteReferenceInSavedFileIsRejected() throws {
        let file = try fixture()
        try Data(#"{"version":1,"urls":["https://example.test/remote.mp4"]}"#.utf8).write(to: file.url)
        XCTAssertThrowsError(try file.load())
    }

    @MainActor
    func testReplacementPersistsInOriginalOrderAndRefusesExistingEntry() async throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        let original = URL(fileURLWithPath: "/fixture/missing.mp4")
        let other = URL(fileURLWithPath: "/fixture/other.mp4")
        let moved = URL(fileURLWithPath: "/fixture/moved.mp4")
        let imported = await store.importSelected([original, other])
        XCTAssertEqual(imported?.accepted, [original, other])
        let duplicate = await store.replaceReference(original, with: other)
        XCTAssertFalse(duplicate)
        let replaced = await store.replaceReference(original, with: moved)
        XCTAssertTrue(replaced)
        XCTAssertEqual(try file.load().entries.map(\.url), [moved, other])
        let stale = await store.replaceReference(original, with: other)
        XCTAssertFalse(stale)
        XCTAssertEqual(store.catalog.entries.map(\.url), [moved, other])
    }

    @MainActor
    func testFailedReplacementWriteDoesNotChangeCatalog() async throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        let original = URL(fileURLWithPath: "/fixture/missing.mp4")
        let imported = await store.importSelected([original])
        XCTAssertEqual(imported?.accepted, [original])
        try FileManager.default.removeItem(at: file.url)
        try FileManager.default.createDirectory(at: file.url, withIntermediateDirectories: false)
        let replaced = await store.replaceReference(original, with: URL(fileURLWithPath: "/fixture/moved.mp4"))
        XCTAssertFalse(replaced)
        XCTAssertEqual(store.catalog.entries.map(\.url), [original])
        XCTAssertNotNil(store.message)
    }

    @MainActor
    func testSecondStoreMergesImportsAndStaleRelinkCannotUndoLatestLocation() async throws {
        let file = try fixture()
        let first = LibraryStore(file: file)
        let second = LibraryStore(file: file)
        let original = URL(fileURLWithPath: "/fixture/original.mp4")
        let extra = URL(fileURLWithPath: "/fixture/extra.wav")
        let moved = URL(fileURLWithPath: "/fixture/moved.mp4")
        let stale = URL(fileURLWithPath: "/fixture/stale.mp4")
        let imported = await first.importSelected([original])
        let laterImport = await second.importSelected([extra])
        XCTAssertEqual(imported?.accepted, [original])
        XCTAssertEqual(laterImport?.accepted, [extra])
        XCTAssertEqual(try file.load().entries.map(\.url), [original, extra])
        let replaced = await first.replaceReference(original, with: moved)
        let outdated = await second.replaceReference(original, with: stale)
        XCTAssertTrue(replaced)
        XCTAssertFalse(outdated)
        XCTAssertEqual(second.catalog.entries.map(\.url), [moved, extra])
        XCTAssertEqual(try file.load().entries.map(\.url), [moved, extra])
    }

    @MainActor
    func testBusyWriterReturnsWithoutPublishingOrBlocking() async throws {
        let file = try fixture()
        let store = LibraryStore(file: file)
        let candidate = URL(fileURLWithPath: "/fixture/audio.wav")
        let lock = file.url.deletingLastPathComponent().appendingPathComponent(".catalog.json.lock")
        do {
            let fd = open(lock.path, O_CREAT | O_RDWR, 0o600)
            guard fd >= 0 else { return XCTFail("Couldn’t open fixture lock") }
            defer { _ = close(fd) }
            XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
            let rejected = await store.importSelected([candidate])
            XCTAssertNil(rejected)
            XCTAssertTrue(store.catalog.entries.isEmpty)
            XCTAssertNotNil(store.message)
        }
        let imported = await store.importSelected([candidate])
        XCTAssertEqual(imported?.accepted, [candidate])
    }

    @MainActor
    func testCatalogDoesNotFollowSymlinkOrLoadDuplicateReferences() async throws {
        let file = try fixture()
        let other = file.url.deletingLastPathComponent().appendingPathComponent("untouched.json")
        let data = Data(#"{"version":1,"urls":[]}"#.utf8)
        try data.write(to: other)
        try FileManager.default.createSymbolicLink(at: file.url, withDestinationURL: other)
        XCTAssertThrowsError(try file.load())
        let imported = await LibraryStore(file: file).importSelected([URL(fileURLWithPath: "/fixture/audio.wav")])
        XCTAssertNil(imported)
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
