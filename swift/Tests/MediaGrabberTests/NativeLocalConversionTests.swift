import Foundation
import MorganBackendClient
import XCTest
@testable import MediaGrabber

final class NativeLocalConversionTests: XCTestCase {
    func testLibraryHandoffRequiresAnAvailableLocalVideo() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let video = directory.appendingPathComponent("video.mp4")
        let audio = directory.appendingPathComponent("audio.wav")
        XCTAssertFalse(NativeLocalConversion.canPrepare(video))
        try Data([1]).write(to: video)
        try Data([1]).write(to: audio)
        XCTAssertTrue(NativeLocalConversion.canPrepare(video))
        XCTAssertFalse(NativeLocalConversion.canPrepare(audio))
        XCTAssertFalse(NativeLocalConversion.canPrepare(try XCTUnwrap(URL(string: "https://example.test/video.mp4"))))
    }

    func testWorkerExitStatusesMapToActionableFailures() throws {
        try NativeLocalConversion.checkWorkerStatus(0)
        let expected: [(Int32, NativeLocalConversion.Failure)] = [
            (1, .failed), (3, .incompatiblePreset), (4, .outputAlreadyExists),
            (5, .storageFull), (6, .destinationChanged), (255, .failed),
        ]
        for (status, failure) in expected {
            XCTAssertThrowsError(try NativeLocalConversion.checkWorkerStatus(status)) {
                XCTAssertEqual($0 as? NativeLocalConversion.Failure, failure)
            }
        }
        XCTAssertThrowsError(try NativeLocalConversion.checkWorkerStatus(2)) { XCTAssertTrue($0 is CancellationError) }
    }

    func testOutputNamePreservesReadableTitleAndBoundsUnicode() {
        XCTAssertEqual(NativeLocalConversion.outputName(for: URL(fileURLWithPath: "/tmp/Family: 2026.mov")),
                       "Family_ 2026 - Converted.mp4")
        let long = URL(fileURLWithPath: "/tmp/" + String(repeating: "🎬", count: 80) + ".mov")
        let output = NativeLocalConversion.outputName(for: long)
        XCTAssertLessThanOrEqual(output.utf8.count, 180)
        XCTAssertTrue(output.hasSuffix(" - Converted.mp4"))
        XCTAssertFalse(output.contains("�"))
    }

    func testRunningConversionStreamsProgressAndCancellationClosesWorkerInput() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Input.mov")
        let original = Data([1, 2, 3])
        try original.write(to: source)
        let executable = root.appendingPathComponent("conversion-peer")
        let ready = root.appendingPathComponent("ready")
        try """
        #!/bin/bash
        [[ "$6" == "small-file" && "$7" == "720p" && "$8" == "strip" && "$9" == "Input - Converted.mp4" ]] || exit 1
        printf '\\005\\005\\002\\036\\144'
        printf ready > "${2%/*}/ready"
        IFS= read -r -t 10 request
        [[ $? == 1 ]] && exit 2
        exit 1
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let worker = WorkerConfiguration(executable: executable, arguments: [])
        let (updates, progress) = AsyncStream<Int>.makeStream()
        let received = expectation(description: "Progress arrives before the worker exits")
        let observer = Task {
            var values: [Int] = []
            for await value in updates {
                values.append(value)
                if value == 30 { received.fulfill() }
            }
            return values
        }
        defer { observer.cancel() }
        let job = Task {
            try await NativeLocalConversion.convert(source, in: root, worker: worker, preset: .smallFile,
                                                    resolution: .compact, keepSubtitles: false, progress: progress)
        }
        defer { job.cancel() }
        for _ in 0..<250 {
            if FileManager.default.fileExists(atPath: ready.path) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "Conversion worker did not start")
        await fulfillment(of: [received], timeout: 3)
        job.cancel()
        do {
            _ = try await job.value
            XCTFail("The cancelled conversion must not succeed")
        } catch is CancellationError {
            XCTAssertEqual(try Data(contentsOf: source), original)
        } catch {
            XCTFail("Expected worker cancellation, got \(error)")
        }
        let values = await observer.value
        XCTAssertEqual(values, [5, 30])
    }
}
