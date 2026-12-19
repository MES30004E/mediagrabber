import Foundation
import MorganBackendClient
import XCTest
@testable import MediaGrabber

final class NativeLocalConversionTests: XCTestCase {
    func testCancellingRunningConversionClosesWorkerInput() async throws {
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
        printf ready > "${2%/*}/ready"
        IFS= read -r -t 10 request
        [[ $? == 1 ]] && exit 2
        exit 1
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let worker = WorkerConfiguration(executable: executable, arguments: [])
        let job = Task { try await NativeLocalConversion.convert(source, in: root, worker: worker) }
        defer { job.cancel() }
        for _ in 0..<250 {
            if FileManager.default.fileExists(atPath: ready.path) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "Conversion worker did not start")
        job.cancel()
        do {
            _ = try await job.value
            XCTFail("The cancelled conversion must not succeed")
        } catch is CancellationError {
            XCTAssertEqual(try Data(contentsOf: source), original)
        } catch {
            XCTFail("Expected worker cancellation, got \(error)")
        }
    }
}
