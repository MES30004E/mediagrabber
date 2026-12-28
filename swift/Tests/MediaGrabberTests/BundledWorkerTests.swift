import Foundation
import MorganBackendClient
import XCTest
@testable import MediaGrabber

final class BundledWorkerTests: XCTestCase {
    func testReadinessSeparatesMissingToolsFromUnreportedTools() {
        XCTAssertEqual(DownloadReadiness.mediaToolResult(["ffmpeg": false]),
                       "Not found: FFmpeg. Not reported: FFprobe. Conversion and subtitle embedding may be unavailable.")
        XCTAssertTrue(DownloadReadiness.mediaToolResult(nil).hasPrefix("Not reported: FFmpeg, FFprobe."))
        XCTAssertEqual(DownloadReadiness.mediaToolResult(["ffmpeg": true, "ffprobe": true]),
                       "FFmpeg and FFprobe were found.")
    }

    func testReadinessSummaryContainsOnlyFixedFieldsAndToolStates() {
        let report = DownloadReadiness.supportSummary(workerAvailable: true, transfersEnabled: false, status: .responding,
                                                       ffmpeg: true, ffprobe: nil)
        XCTAssertEqual(report.components(separatedBy: "\n"), [
            "MediaGrabber native readiness", "App version: unknown", "Protocol: \(ProtocolContract.version)", "Build: analysis only",
            "Media worker: responding", "yt-dlp package: not reported", "FFmpeg: found", "FFprobe: unknown",
            "Codec operation and online access: not tested",
        ])
        XCTAssertEqual(DownloadReadiness.buildIdentity(version: "0.1.0", revision: String(repeating: "abcd", count: 10)),
                       "0.1.0 (abcdabcdabcd)")
        XCTAssertEqual(DownloadReadiness.buildIdentity(version: "/private/path", revision: "https://example.test"), "unknown")
    }

    func testReadinessRejectsVersionTextWithPathsAndReportsRecognizedVersions() {
        for value in ["2026.12.20", "2026.12.20.123456"] {
            XCTAssertEqual(DownloadReadiness.packageVersion(value), value)
        }
        for value in [nil, "/fixture/private", "2026.12.20\n", "2026.12.20.abcdef"] as [String?] {
            XCTAssertNil(DownloadReadiness.packageVersion(value))
            let report = DownloadReadiness.supportSummary(workerAvailable: true, transfersEnabled: false,
                status: .responding, ffmpeg: nil, ffprobe: nil, ytDlpPackageVersion: value)
            XCTAssertTrue(report.contains("yt-dlp package: not reported"))
        }
    }

    @MainActor
    func testReadinessUsesRealWorkerWithoutSubmittingAnalysis() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.appendingPathComponent("src").path
        let service = PreviewService(configuration: WorkerConfiguration(executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_transfer_fixture.py").path],
            workingDirectory: root, environment: environment))
        let readiness = NativeReadinessCheck()
        let task = try XCTUnwrap(readiness.start {
            let result = try await service.checkRuntime()
            XCTAssertFalse(result.durableJobs)
            return result
        })
        XCTAssertNil(readiness.start { throw CancellationError() })
        XCTAssertFalse(readiness.beginReview())
        await task.value
        XCTAssertEqual(readiness.status, .responding)
        XCTAssertEqual(readiness.tools, ["ffmpeg": true, "ffprobe": true])
        XCTAssertNotNil(readiness.ytDlpPackageVersion)
        XCTAssertTrue(readiness.message?.contains("Codecs and online access were not tested") == true)
        XCTAssertTrue(readiness.beginReview())
        XCTAssertTrue(readiness.beginReview())
        readiness.endReview()
        XCTAssertNil(readiness.start { throw CancellationError() })
        readiness.endReview()
    }

    @MainActor
    func testCancelledReadinessKeepsItsSlotUntilCleanupAndClearsTheResult() async throws {
        let readiness = NativeReadinessCheck()
        let task = try XCTUnwrap(readiness.start { throw CancellationError() })
        readiness.cancel()
        XCTAssertTrue(readiness.isChecking)
        XCTAssertFalse(readiness.beginReview())
        await task.value
        XCTAssertFalse(readiness.isChecking)
        XCTAssertEqual(readiness.status, .cancelled)
        XCTAssertNil(readiness.tools)
        XCTAssertTrue(readiness.beginReview())
        readiness.endReview()
    }

    func testDownloadReadinessDoesNotMistakeAnalysisForTransferPermission() {
        XCTAssertTrue(DownloadReadiness.scope(workerAvailable: false, transfersEnabled: true)
            .contains("Local Library playback is still available"))
        XCTAssertTrue(DownloadReadiness.scope(workerAvailable: true, transfersEnabled: false)
            .contains("downloads are disabled"))
        XCTAssertTrue(DownloadReadiness.scope(workerAvailable: true, transfersEnabled: true)
            .contains("Downloads are enabled"))
    }

    func testLocalConversionRequiresNativeWorkerAndMediaEnabledBundle() {
        let executable = URL(fileURLWithPath: "/fixture/MediaGrabberWorker")
        let bundled = WorkerConfiguration(executable: executable, arguments: [])
        let sourceMode = WorkerConfiguration(executable: executable, arguments: ["-m", "worker"])
        XCTAssertNil(BundledWorker.conversionConfiguration(nil, packaging: "embedded-worker"))
        XCTAssertNil(BundledWorker.conversionConfiguration(sourceMode, packaging: "embedded-worker"))
        for mode in [nil, "none", "unrecognized"] as [String?] {
            XCTAssertNil(BundledWorker.conversionConfiguration(bundled, packaging: mode))
        }
        for mode in ["embedded-worker", "adjacent-tools"] {
            XCTAssertEqual(BundledWorker.conversionConfiguration(bundled, packaging: mode)?.executable, executable)
        }
    }

    func testReviewedDownloadsRequireTheExplicitEmbeddedWorkerCapability() {
        let file = URL(fileURLWithPath: "/fixture/MediaGrabberWorker")
        let frozen = WorkerConfiguration(executable: file, arguments: [])
        let source = WorkerConfiguration(executable: file, arguments: ["-m", "worker"])
        let unrelated = WorkerConfiguration(executable: URL(fileURLWithPath: "/fixture/python"), arguments: [])
        XCTAssertTrue(BundledWorker.permitsReviewedDownloads(frozen, packaging: "embedded-worker", enabled: true))
        XCTAssertFalse(BundledWorker.permitsReviewedDownloads(frozen, packaging: "embedded-worker", enabled: false))
        for mode in [nil, "none", "adjacent-tools", "unrecognized"] as [String?] {
            XCTAssertFalse(BundledWorker.permitsReviewedDownloads(frozen, packaging: mode, enabled: true))
        }
        for worker in [nil, source, unrelated] as [WorkerConfiguration?] {
            XCTAssertFalse(BundledWorker.permitsReviewedDownloads(worker, packaging: "embedded-worker", enabled: true))
        }
    }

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
