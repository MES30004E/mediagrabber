import Foundation
import XCTest
@testable import MediaGrabber

final class TransferPreferenceEditTests: XCTestCase {
    func testExactStreamsAreSingleItemOnlyAndDoNotBecomeSavedDefaults() throws {
        let request = UUID(), a = UUID(), b = UUID()
        let one = try XCTUnwrap(TransferPreferences.OverrideEdit(request: request, selected: [a], visible: [a, b]))
        let many = try XCTUnwrap(TransferPreferences.OverrideEdit(request: request, selected: [a, b], visible: [a, b]))
        let stream = TransferPreferences(videoFormatID: "137", audioFormatID: "140")
        let override = try XCTUnwrap(one.updated([:], using: stream, current: one)?[a])
        XCTAssertEqual(override.options(downloadDir: "/fixture").videoFormatID, "137")
        XCTAssertEqual(override.options(downloadDir: "/fixture").audioFormatID, "140")
        XCTAssertNil(many.updated([:], using: stream, current: many))
        XCTAssertNil(one.updated([:], using: .init(output: .mp3, videoFormatID: "137"), current: one))
        XCTAssertNil(one.updated([:], using: .init(audioLanguage: "fr", audioFormatID: "140"), current: one))
        XCTAssertNil(one.updated([:], using: .init(videoFormatID: "best[height=720]"), current: one))
        let restored = TransferPreferences.restore(try XCTUnwrap(override.savedData()))
        XCTAssertNil(restored.videoFormatID)
        XCTAssertNil(restored.audioFormatID)
    }

    func testRequiredAudioLanguageIsSingleItemOnlyAndNeverSavedAsBatchDefault() throws {
        let a = UUID(), b = UUID(), request = UUID()
        let one = try XCTUnwrap(TransferPreferences.OverrideEdit(request: request, selected: [a], visible: [a, b]))
        let both = try XCTUnwrap(TransferPreferences.OverrideEdit(request: request, selected: [a, b], visible: [a, b]))
        let chosen = TransferPreferences(audioLanguage: "pt-BR")
        let applied = try XCTUnwrap(one.updated([:], using: chosen, current: one))
        XCTAssertEqual(applied[a]?.options(downloadDir: "/fixture").audioLanguage, "pt-BR")
        XCTAssertTrue(chosen.summary.contains("pt-BR"))
        XCTAssertNil(both.updated([:], using: chosen, current: both))
        XCTAssertNil(one.updated([:], using: .init(audioLanguage: "en,fr"), current: one))
        XCTAssertNil(TransferPreferences.restore(try XCTUnwrap(chosen.savedData())).audioLanguage)
    }

    func testBulkEditReplacesOnlySelectedVisibleOverrides() throws {
        let first = UUID(), second = UUID(), offPage = UUID(), unselected = UUID()
        let edit = try XCTUnwrap(TransferPreferences.OverrideEdit(request: UUID(),
            selected: [first, second, offPage], visible: [first, second, unselected]))
        var prior = TransferPreferences(), replacement = TransferPreferences()
        prior.output = .mkv
        replacement.output = .mp3
        replacement.subtitles = .sidecar
        replacement.subtitleLanguage = "fr"
        let existing = [first: prior, offPage: prior, unselected: prior]

        let updated = try XCTUnwrap(edit.updated(existing, using: replacement, current: edit))
        XCTAssertEqual(updated, [first: replacement, second: replacement, offPage: prior, unselected: prior])
        XCTAssertEqual(edit.updated(updated, using: nil, current: edit), [offPage: prior, unselected: prior])
    }

    func testEditCannotApplyAfterReviewOrPageSelectionChanges() throws {
        let request = UUID(), first = UUID(), second = UUID()
        let edit = try XCTUnwrap(TransferPreferences.OverrideEdit(request: request,
            selected: [first, second], visible: [first, second]))
        let changedPage = TransferPreferences.OverrideEdit(request: request, selected: [first, second], visible: [second])
        let changedReview = TransferPreferences.OverrideEdit(request: UUID(), selected: [first, second], visible: [first, second])
        XCTAssertNil(edit.updated([:], using: .init(), current: changedPage))
        XCTAssertNil(edit.updated([:], using: nil, current: changedReview))
        XCTAssertNil(TransferPreferences.OverrideEdit(request: request, selected: [first], visible: [second]))
    }

    func testBulkEditRejectsInvalidOptionsWithoutReplacingPriorOverrides() throws {
        let item = UUID()
        let edit = try XCTUnwrap(TransferPreferences.OverrideEdit(request: UUID(), selected: [item], visible: [item]))
        var invalid = TransferPreferences()
        invalid.subtitles = .sidecar
        invalid.subtitleLanguage = "not a language tag"
        XCTAssertNil(edit.updated([item: .init()], using: invalid, current: edit))
    }
}
