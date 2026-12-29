import Foundation
import XCTest
import UniformTypeIdentifiers
@testable import MediaGrabber

final class LocalMediaCatalogTests: XCTestCase {
    func testLibraryRemovalSelectionCannotIncludeOffPageOrFilteredRows() async throws {
        var catalog = LocalMediaCatalog()
        let urls = (0..<201).map { URL(fileURLWithPath: "/fixture/movie-\($0).mp4") }
        let audio = URL(fileURLWithPath: "/fixture/voice.wav")
        catalog.add(urls + [audio])
        let result = try await catalog.search("", kind: .video, order: .recent)
        let selected: Set<URL> = [urls[0], urls[1], audio]
        XCTAssertEqual(result.visibleSelection(selected, on: 0), [urls[1]])
        XCTAssertEqual(result.visibleSelection(selected, on: 1), [urls[0]])
    }

    func testFallbackContainerTypesAreSelectableWithoutClaimingPlaybackSupport() throws {
        for ext in ["mkv", "webm", "avi", "m2ts"] {
            let source = URL(fileURLWithPath: "/fixture/video.\(ext.uppercased())")
            XCTAssertEqual(LocalMediaCatalog.kind(of: source), .video)
            let type = try XCTUnwrap(UTType(filenameExtension: ext))
            XCTAssertTrue(LocalMediaCatalog.videoPickerTypes.contains(type))
        }
        for ext in ["opus", "flac"] {
            let source = URL(fileURLWithPath: "/fixture/audio.\(ext)")
            XCTAssertEqual(LocalMediaCatalog.kind(of: source), .audio)
            XCTAssertTrue(LocalMediaCatalog.mediaPickerTypes.contains(try XCTUnwrap(UTType(filenameExtension: ext))))
        }
        XCTAssertEqual(LocalMediaCatalog.kind(of: URL(fileURLWithPath: "/fixture/caption.srt")), .other)
    }

    func testHistoryImportCanExcludeSidecars() {
        XCTAssertEqual(LocalMediaCatalog.kind(of: URL(fileURLWithPath: "/fixture/movie.mp4")), .video)
        XCTAssertEqual(LocalMediaCatalog.kind(of: URL(fileURLWithPath: "/fixture/audio.wav")), .audio)
        XCTAssertEqual(LocalMediaCatalog.kind(of: URL(fileURLWithPath: "/fixture/subtitle.vtt")), .other)
    }

    func testImportRetainsOnlyExplicitLocalReferencesWithoutFilesystemAccess() throws {
        var catalog = LocalMediaCatalog()
        let first = URL(fileURLWithPath: "/missing-fixture/one.mp4")
        let alias = URL(fileURLWithPath: "/missing-fixture/other/../one.mp4")
        let remote = try XCTUnwrap(URL(string: "https://example.test/one.mp4"))
        let networkAuthority = try XCTUnwrap(URL(string: "file://example.test/one.mp4"))
        XCTAssertEqual(catalog.add([first, alias, remote, networkAuthority]), [first, first])
        XCTAssertEqual(catalog.entries.map(\.id), [first])
    }

    func testSearchFilterAndOrderKeepStableReferences() {
        var catalog = LocalMediaCatalog()
        let first = URL(fileURLWithPath: "/fixture/clip 10.mp4")
        let second = URL(fileURLWithPath: "/fixture/clip 2.mp4")
        let audio = URL(fileURLWithPath: "/fixture/clip audio.wav")
        catalog.add([first, second, audio])
        XCTAssertEqual(catalog.matching(" CLIP ", kind: .video, order: .title).map(\.id), [second, first])
        XCTAssertEqual(catalog.matching("", kind: .audio, order: .recent).map(\.id), [audio])
        XCTAssertEqual(catalog.matching("", kind: .all, order: .recent).map(\.id), [audio, second, first])
        XCTAssertTrue(catalog.matching("absent", kind: .all, order: .title).isEmpty)
    }

    func testTitleOrderAndFilteringUpdateAfterRelinkWithoutChangingRecentOrder() {
        var catalog = LocalMediaCatalog()
        let first = URL(fileURLWithPath: "/fixture/clip 10.mp4")
        let second = URL(fileURLWithPath: "/fixture/clip 2.mp4")
        let moved = URL(fileURLWithPath: "/fixture/clip 1.mp4")
        catalog.add([first, second])
        XCTAssertEqual(catalog.matching("", kind: .video, order: .title).map(\.id), [second, first])
        XCTAssertTrue(catalog.replaceReference(first, with: moved))
        XCTAssertEqual(catalog.matching("", kind: .video, order: .title).map(\.id), [moved, second])
        XCTAssertEqual(catalog.matching("", kind: .video, order: .recent).map(\.id), [second, moved])
        XCTAssertEqual(catalog.matching("clip 1", kind: .video, order: .title).map(\.id), [moved])
    }

    func testLargeBackgroundSearchPreservesOrderingAndSelectionIndex() async throws {
        var catalog = LocalMediaCatalog()
        let urls = (0..<5_000).map { index in
            URL(fileURLWithPath: "/fixture/Clip \(index).\(index.isMultiple(of: 2) ? "mkv" : "flac")")
        }
        catalog.add(urls)
        let audio = try await catalog.search(" CLIP ", kind: .audio, order: .title)
        let expectedAudio = urls.enumerated().filter { !$0.offset.isMultiple(of: 2) }.map { $0.element }
        XCTAssertEqual(audio.entries.map(\.id), expectedAudio)
        XCTAssertEqual(audio.byID.count, 2_500)
        XCTAssertNil(audio.byID[urls[0]])
        XCTAssertEqual(audio.byID[urls[1]]?.kind, .audio)
        let recent = try await catalog.search("", kind: .all, order: .recent)
        XCTAssertEqual(recent.entries.map(\.id), Array(urls.reversed()))
        XCTAssertEqual(recent.pageCount, 25)
        XCTAssertEqual(recent.page(0).count, 200)
        XCTAssertEqual(recent.page(24).last?.id, urls[0])
        XCTAssertEqual(recent.page(containing: urls[0]), 24)
        XCTAssertTrue(recent.page(25).isEmpty)
        XCTAssertEqual(audio.pageCount, 13)
        XCTAssertEqual(audio.page(12).count, 100)
    }

    func testCancelledSearchDoesNotPublishResultsAndRevisionChangesOnRelink() async throws {
        var catalog = LocalMediaCatalog()
        let first = URL(fileURLWithPath: "/fixture/old.mkv")
        let moved = URL(fileURLWithPath: "/fixture/new.mkv")
        catalog.add([first])
        let previous = catalog
        catalog.add([first])
        XCTAssertEqual(catalog.revision, previous.revision)
        XCTAssertTrue(catalog.replaceReference(first, with: moved))
        XCTAssertNotEqual(catalog.revision, previous.revision)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await previous.search("old", kind: .video, order: .recent)
        }
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled search returned results")
        } catch is CancellationError {}
        let current = try await catalog.search("new", kind: .video, order: .recent)
        XCTAssertEqual(current.entries.map(\.id), [moved])
        XCTAssertNil(current.byID[first])
    }
}
