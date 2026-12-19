import Foundation
import MorganBackendClient
import XCTest
@testable import MediaGrabber

final class TransferProgressTests: XCTestCase {
    func testUnknownTotalRemainsIndeterminateEvenIfPercentIsProvided() throws {
        let result = TransferProgressSnapshot(try event(total: nil, percent: 50, estimated: true))
        XCTAssertNil(result.fraction)
        XCTAssertFalse(result.estimated)
        XCTAssertEqual(result.downloadedBytes, 12)
        XCTAssertEqual(result.bytesPerSecond, 6)
    }

    func testKnownAndEstimatedTotalsRemainDistinct() throws {
        XCTAssertEqual(TransferProgressSnapshot(try event(total: 24, percent: 50, estimated: true)).fraction, 0.5)
        XCTAssertTrue(TransferProgressSnapshot(try event(total: 24, percent: 50, estimated: true)).estimated)
        XCTAssertFalse(TransferProgressSnapshot(try event(total: 24, percent: 50, estimated: false)).estimated)
    }

    func testZeroTotalAndInvalidPercentDoNotMasqueradeAsCompletion() throws {
        XCTAssertNil(TransferProgressSnapshot(try event(total: 0, percent: 100, estimated: true)).fraction)
        XCTAssertNil(TransferProgressSnapshot(try event(total: 24, percent: -1, estimated: false)).fraction)
    }

    private func event(total: Double?, percent: Double?, estimated: Bool) throws -> MorganBackendClient.Progress {
        let payload: [String: Any] = [
            "stage": "Downloading", "downloaded_bytes": 12, "speed_bytes_per_second": 6,
            "total_bytes": total.map { $0 as Any } ?? NSNull(),
            "percent": percent.map { $0 as Any } ?? NSNull(), "total_is_estimate": estimated
        ]
        return try JSONDecoder().decode(MorganBackendClient.Progress.self,
                                        from: JSONSerialization.data(withJSONObject: payload))
    }
}
