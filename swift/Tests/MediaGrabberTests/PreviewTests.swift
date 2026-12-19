import Foundation
import MorganBackendClient
import XCTest
@testable import MediaGrabber

final class PreviewTests: XCTestCase {
    func testReviewedItemTransfersThroughSameActualWorker() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: output) }
        let destination = try TransferDestination.reserve(in: output)
        let journal = TransferJournal(directory: output.appendingPathComponent("journal"))
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.appendingPathComponent("src").path
        let service = PreviewService(configuration: WorkerConfiguration(
            executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_transfer_fixture.py").path],
            workingDirectory: root, environment: environment
        ))
        let result = try await service.withReviewedPreview(["https://example.test/reviewed-fixture"]) { preview, owner in
            let source = try XCTUnwrap(preview.state.selected.first)
            return try await ReviewedTransfer.one(selection: preview.state, sourceID: source, preview: preview, owner: owner,
                                                  destination: destination, journal: journal,
                                                  timeoutNanoseconds: 10_000_000_000)
        }
        let expected = destination.directory.appendingPathComponent("reviewed-fixture.mp4")
        XCTAssertEqual(result.status, "Completed")
        XCTAssertEqual(result.finalFiles, [expected.path])
        XCTAssertEqual(try Data(contentsOf: expected), Data("synthetic transfer".utf8))
        let reopened = TransferJournal(directory: output.appendingPathComponent("journal"))
        let recovered = try await reopened.recover()
        XCTAssertEqual(recovered.map(\.state), [.completed])
        XCTAssertEqual(recovered.first?.files, [expected.path])
    }

    func testInputPreservesExtractorAliasesAndOrdinarySearch() {
        XCTAssertEqual(PreviewState.inputs(from: " :ytwatchlater \r\n\n artist - track \n"),
                       [":ytwatchlater", "artist - track"])
    }

    func testCompletionFromAnOldRequestDoesNotFinishTheCurrentPreview() throws {
        var preview = PreviewState()
        let current = UUID()
        preview.begin(current)
        preview.accept(try completion(UUID(), count: 0))
        XCTAssertEqual(preview.stage, .analysing)
        preview.accept(try completion(current, count: 0))
        XCTAssertEqual(preview.stage, .ready)
        XCTAssertNil(preview.requestID)
        XCTAssertTrue(preview.rows.isEmpty)
    }

    func testCompletionCannotPublishAnIncompleteResultSet() throws {
        var preview = PreviewState()
        let id = UUID()
        preview.begin(id)
        preview.accept(try completion(id, count: 1))
        XCTAssertEqual(preview.stage, .failed)
        XCTAssertTrue(preview.selected.isEmpty)
    }

    func testSpotifyCandidatesRequireExplicitSelectionEvenInMixedBatches() throws {
        var preview = PreviewState()
        let request = UUID(), plain = UUID(), scored = UUID(), unscored = UUID()
        preview.begin(request)
        try preview.accept(item(request, source: plain, origin: "https://example.test/one"))
        try preview.accept(item(request, source: scored, origin: "https://open.spotify.com/track/one", confidence: 97))
        try preview.accept(item(request, source: unscored, origin: "https://open.spotify.com/track/two"))
        try preview.accept(completion(request, count: 3))
        XCTAssertTrue(preview.requiresMatchReview)
        XCTAssertEqual(preview.selected, [plain])
        preview.select([])
        preview.selectAll()
        XCTAssertEqual(preview.selected, [plain])
        preview.select([unscored])
        preview.selectAll()
        XCTAssertEqual(preview.selected, [plain, unscored])
    }

    private func item(_ id: UUID, source: UUID, origin: String, confidence: Double? = nil) throws -> BackendMessage {
        let fields: [String: Any] = [
            "source_id": source.uuidString, "title": "Synthetic match", "uploader": "",
            "display_url": "https://youtube.test/watch", "original_display_url": origin,
            "source": "Youtube", "collection_title": "", "collection_type": "",
            "confidence": confidence.map { $0 as Any } ?? NSNull(),
            "available_subtitles": [], "automatic_captions": []
        ]
        return try BackendMessage.decode(JSONSerialization.data(withJSONObject: [
            "protocol_version": ProtocolContract.version, "kind": "event", "type": "analysis.item",
            "request_id": id.uuidString, "session_id": UUID().uuidString,
            "job_id": NSNull(), "source_id": source.uuidString,
            "timestamp": "2026-01-01T00:00:00Z", "sequence": 2,
            "payload": ["item": fields]
        ]))
    }

    private func completion(_ id: UUID, count: Int) throws -> BackendMessage {
        try BackendMessage.decode(JSONSerialization.data(withJSONObject: [
            "protocol_version": ProtocolContract.version, "kind": "event", "type": "analysis.completed",
            "request_id": id.uuidString, "session_id": UUID().uuidString,
            "job_id": NSNull(), "source_id": NSNull(),
            "timestamp": "2026-01-01T00:00:00Z", "sequence": 2,
            "payload": ["count": count, "effective_authentication": "None"]
        ]))
    }

    func testWorkspaceAnalysisUsesActualWorkerWithSyntheticExtractor() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.appendingPathComponent("src").path
        let service = PreviewService(configuration: WorkerConfiguration(
            executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_subprocess_fixture.py").path],
            workingDirectory: root, environment: environment
        ))
        let (state, owner) = try await service.withReviewedPreview([":ytwatchlater"]) { preview, client in
            XCTAssertEqual(preview.state.stage, .ready)
            let lifecycle = await client.lifecycle()
            XCTAssertEqual(lifecycle, .ready)
            let pong = try await client.send(.ping)
            XCTAssertEqual(pong.type, "session.ping")
            return (preview.state, client)
        }
        let closed = await owner.lifecycle()
        XCTAssertEqual(closed, .stopped)
        var result = state
        XCTAssertEqual(result.stage, .ready)
        let item = try XCTUnwrap(result.rows.first)
        XCTAssertEqual(item.displayURL, "https://youtube.test/watch")
        XCTAssertEqual(result.selected, [item.sourceID])
        result.select([UUID()])
        XCTAssertTrue(result.selected.isEmpty)
        result.selectAll()
        XCTAssertEqual(result.selected, [item.sourceID])
    }
}
