import Foundation
import MorganBackendClient

struct TransferProgressSnapshot: Equatable, Sendable {
    let stage: String
    let downloadedBytes: Int64
    let bytesPerSecond: Int64
    let fraction: Double?
    let estimated: Bool

    init(_ value: MorganBackendClient.Progress) {
        stage = value.stage.isEmpty ? "Downloading…" : value.stage
        downloadedBytes = Self.byteCount(value.downloadedBytes)
        bytesPerSecond = Self.byteCount(value.speedBytesPerSecond)
        if let total = value.totalBytes, total.isFinite, total > 0,
           let percent = value.percent, percent.isFinite, percent >= 0 {
            fraction = min(percent, 100) / 100
        } else {
            fraction = nil
        }
        estimated = fraction != nil && value.totalIsEstimate
    }

    private static func byteCount(_ value: Double) -> Int64 {
        guard value.isFinite, value > 0 else { return 0 }
        return value >= Double(Int64.max) ? Int64.max : Int64(value)
    }
}
