import Foundation
import MorganBackendClient
import XCTest
@testable import MediaGrabber

final class ReviewedMediaDetailsTests: XCTestCase {
    func testReportedLanguagesKeepSourceAndExactCodeWithoutAdmittingUnsafeTags() throws {
        let item = try decodeItem(duration: 3723.5,
            normal: ["zh-Hant", "en", "en", "live_chat", "es.*", "fr\n"],
            captions: ["ja", "en", "lang,other", "https://example.test/private"])
        let details = ReviewedMediaDetails(item)
        XCTAssertEqual(details.durationLabel, "1:02:03")
        XCTAssertEqual(details.languages(for: .manual), ["en", "zh-Hant"])
        XCTAssertEqual(details.languages(for: .automatic), ["en", "ja"])
        XCTAssertEqual(details.languages(for: .both), ["en", "ja", "zh-Hant"])
    }

    func testShowingMetadataNeverTurnsOnOrChangesSubtitleOptions() throws {
        let details = ReviewedMediaDetails(try decodeItem(duration: 61, normal: ["fr"], captions: ["de"]))
        var request = TransferPreferences(subtitles: .sidecar, subtitleSource: .manual, subtitleLanguage: "es")
        XCTAssertFalse(details.choose("de", preferences: &request))
        XCTAssertEqual(request.subtitleLanguage, "es")
        XCTAssertTrue(details.choose("fr", preferences: &request))
        XCTAssertEqual(request.options(downloadDir: "/fixture").subtitleLanguage, "fr")
        XCTAssertEqual(request.subtitleSource, .manual)
        request.subtitles = .off
        XCTAssertFalse(details.choose("fr", preferences: &request))
        XCTAssertEqual(request.subtitles, .off)
        XCTAssertEqual(details.durationLabel, "1:01")
    }

    func testFlatOrImplausibleMetadataLeavesDetailsUnknown() throws {
        for duration: Double? in [nil, -2, 0, 1e100] {
            let details = ReviewedMediaDetails(try decodeItem(duration: duration, normal: [], captions: []))
            XCTAssertNil(details.durationLabel)
            XCTAssertEqual(details.languages(for: .both), [])
        }
    }

    func testStreamChoicesNeedSomethingToPairWithUnlessTheListIsShortened() throws {
        let audioAndCombined = [format("a", audio: true), format("c", video: true, audio: true)]
        var item = try decodeInspection(audioAndCombined)
        XCTAssertEqual(InspectedStreamChoices(item, preferences: .init()).audio.map(\.id), [])
        XCTAssertEqual(InspectedStreamChoices(item, preferences: .init()).video.map(\.id), ["c"])
        XCTAssertEqual(InspectedStreamChoices(item, preferences: .init(output: .mp3)).audio.map(\.id), ["a"])
        item = try decodeInspection(audioAndCombined, truncated: true)
        XCTAssertEqual(InspectedStreamChoices(item, preferences: .init()).audio.map(\.id), ["a"])

        item = try decodeInspection([format("v", video: true), format("c", video: true, audio: true)])
        XCTAssertEqual(InspectedStreamChoices(item, preferences: .init()).video.map(\.id), ["c"])
        item = try decodeInspection([format("v", video: true), format("a", audio: true, language: "fr")])
        XCTAssertEqual(InspectedStreamChoices(item, preferences: .init()).video.map(\.id), ["v"])
        XCTAssertEqual(InspectedStreamChoices(item, preferences: .init(audioLanguage: "fr")).video.map(\.id), ["v"])
        XCTAssertEqual(InspectedStreamChoices(item, preferences: .init(audioLanguage: "de")).video.map(\.id), [])
    }

    private func format(_ id: String, video: Bool = false, audio: Bool = false, language: String = "") -> [String: Any] {
        ["id": id, "video": video, "audio": audio, "video_only": video && !audio, "audio_only": audio && !video,
         "selectable": true, "extension": "mp4", "language": language, "original": false, "default": false]
    }

    private func decodeInspection(_ formats: [[String: Any]], truncated: Bool = false) throws -> InspectedMedia {
        let row: [String: Any] = [
            "source_id": UUID().uuidString, "available_subtitles": [String](), "automatic_captions": [String](),
            "formats": formats, "formats_truncated": truncated, "exact_stream_selection": true
        ]
        return try JSONDecoder().decode(InspectedMedia.self, from: JSONSerialization.data(withJSONObject: row))
    }

    private func decodeItem(duration: Double?, normal: [String], captions: [String]) throws -> MediaItem {
        var row: [String: Any] = [
            "source_id": UUID().uuidString, "title": "Fixture", "uploader": "Synthetic",
            "display_url": "https://example.test/media", "original_display_url": "https://example.test/media",
            "source": "Fixture", "collection_title": "", "collection_type": "",
            "available_subtitles": normal, "automatic_captions": captions
        ]
        if let duration { row["duration_seconds"] = duration }
        return try JSONDecoder().decode(MediaItem.self, from: JSONSerialization.data(withJSONObject: row))
    }
}
