import Foundation
import XCTest
import UniformTypeIdentifiers
@testable import MediaGrabber

final class LocalMediaCatalogTests: XCTestCase {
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
}
