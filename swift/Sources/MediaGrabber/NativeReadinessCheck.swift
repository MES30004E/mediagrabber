import AppKit
import MorganBackendClient
import SwiftUI

/// One offline probe shared by Settings and every Download window. Reviews
/// may still run in separate windows, but a probe never competes with them.
@MainActor
final class NativeReadinessCheck: ObservableObject {
    @Published private(set) var status = DownloadReadiness.WorkerStatus.notChecked
    @Published private(set) var tools: [String: Bool]?
    @Published private(set) var ytDlpPackageVersion: String?
    @Published private(set) var message: String?
    @Published private(set) var isChecking = false
    @Published private var reviews = 0
    @Published private var conversions = 0
    private var task: Task<Void, Never>?

    /// Work that quitting for an update would interrupt, in any window.
    var isBusy: Bool { isChecking || reviews > 0 || conversions > 0 }
    func beginConversion() { conversions += 1 }
    func endConversion() { if conversions > 0 { conversions -= 1 } }

    var hasReview: Bool { reviews > 0 }

    func beginReview() -> Bool {
        guard !isChecking else { return false }
        reviews += 1
        return true
    }

    func endReview() { if reviews > 0 { reviews -= 1 } }

    @discardableResult
    func start(_ operation: @escaping @MainActor () async throws -> Capabilities) -> Task<Void, Never>? {
        guard !isChecking, !hasReview else { return nil }
        isChecking = true
        status = .notChecked
        tools = nil
        ytDlpPackageVersion = nil
        message = "Checking the media worker…"
        let operationTask = Task { @MainActor in
            defer {
                task = nil
                isChecking = false
            }
            do {
                try Task.checkCancellation()
                let result = try await operation()
                try Task.checkCancellation()
                status = .responding
                tools = result.mediaToolsPresent
                ytDlpPackageVersion = DownloadReadiness.packageVersion(result.ytDlpPackageVersion)
                message = DownloadReadiness.workerResult(result)
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError
                status = cancelled ? .cancelled : .failed
                message = cancelled ? "Worker check cancelled." :
                    "The media worker didn’t respond. Try a complete, compatible MediaGrabber bundle."
            }
        }
        task = operationTask
        return operationTask
    }

    func cancel() { task?.cancel() }
}

@MainActor
struct ReadinessControls: View {
    @ObservedObject var readiness: NativeReadinessCheck
    let service: PreviewService?
    let transfersEnabled: Bool
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(DownloadReadiness.scope(workerAvailable: service != nil, transfersEnabled: transfersEnabled))
                .foregroundColor(.secondary)
            if let service {
                if readiness.isChecking {
                    Button("Cancel Worker Check") { readiness.cancel() }
                } else {
                    Button("Check Media Worker") { readiness.start { try await service.checkRuntime() } }
                        .disabled(readiness.hasReview)
                }
                if let message = readiness.message { Text(message).foregroundColor(.secondary) }
                if readiness.hasReview {
                    Text("Finish or discard the active review before checking the worker.")
                        .foregroundColor(.secondary)
                }
            }
            Button(copied ? "Readiness Summary Copied" : "Copy Readiness Summary") {
                let summary = DownloadReadiness.supportSummary(workerAvailable: service != nil,
                    transfersEnabled: transfersEnabled, status: readiness.status,
                    ffmpeg: readiness.tools?["ffmpeg"], ffprobe: readiness.tools?["ffprobe"],
                    version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                    revision: Bundle.main.object(forInfoDictionaryKey: "MediaGrabberSourceRevision") as? String,
                    ytDlpPackageVersion: readiness.ytDlpPackageVersion)
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(summary, forType: .string)
            }
            .disabled(readiness.isChecking)
        }
        .onChange(of: readiness.isChecking) { _ in copied = false }
    }
}
