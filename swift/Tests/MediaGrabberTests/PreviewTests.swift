import Foundation
import MorganBackendClient
import XCTest
@testable import MediaGrabber

final class PreviewTests: XCTestCase {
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
        var result = try await service.analyse([":ytwatchlater"])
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
