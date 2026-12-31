import AppKit
import Foundation

/// One line from the update command. The worker sends fixed words only.
struct UpdateReport: Decodable, Sendable, Equatable {
    var state: String?
    var reason: String?
    var version: String?
    var size: Int64?
    var progress: String?
    var downloaded: Int64?
    var total: Int64?
    var from: String?
    var to: String?
    var previous: String?
    var staged: String?
}

/// Runs the update commands. Tests replace this with made-up answers.
struct UpdateBackend: Sendable {
    var root: URL
    var app: URL
    var installedVersion: String
    var run: @Sendable (_ arguments: [String], _ progress: @escaping @Sendable (UpdateReport) -> Void) async throws -> UpdateReport
    var startHelper: @Sendable (_ arguments: [String]) throws -> Void

    enum Failure: Error { case unavailable }
}

/// Checks, downloads and installs app updates, only when asked.
@MainActor
final class AppUpdater: ObservableObject {
    enum Phase: Equatable {
        case idle, checking, verifying, preparing, quitting
        case available(version: String, bytes: Int64)
        case downloading(Double?)
        case ready(version: String)
    }
    enum Action: String { case install, restore }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var message: String?
    @Published private(set) var previousVersion: String?
    /// An update that failed after the app quit, shown once in the main window.
    @Published var notice: String?

    let backend: UpdateBackend?
    private let quit: @MainActor () -> Void
    private let defaults: UserDefaults
    private var work: Task<Void, Never>?
    private var opened = false
    private static let seenKey = "NativeUpdateNotice-v1"

    init(backend: UpdateBackend?, defaults: UserDefaults = .standard,
         quit: @escaping @MainActor () -> Void = { NSApplication.shared.terminate(nil) }) {
        self.backend = backend
        self.defaults = defaults
        self.quit = quit
    }

    var isWorking: Bool {
        switch phase {
        case .checking, .verifying, .preparing, .quitting, .downloading: return true
        case .idle, .available, .ready: return false
        }
    }
    var canCancel: Bool { isWorking && phase != .preparing && phase != .quitting }

    /// Tells the waiting helper that this version opens, then reads the result.
    @discardableResult
    func applicationOpened(settleAfter delay: UInt64 = 5_000_000_000) -> Task<Void, Never>? {
        guard !opened, let backend else { return nil }
        opened = true
        guard let record = InstallRecord.read(in: backend.root) else { return nil }
        record.confirm(version: backend.installedVersion, in: backend.root)
        return Task {
            // The helper finishes its own record first when it is still running.
            try? await Task.sleep(nanoseconds: delay)
            guard work == nil, let report = try? await backend.run(["recover", backend.root.path], { _ in }) else { return }
            show(report, token: record.token)
        }
    }

    @discardableResult
    func check() -> Task<Void, Never>? {
        start(.checking) { backend in
            let found = try await backend.run(["check", backend.root.path, backend.app.path], { _ in })
            guard found.state == "available", let version = Self.version(found.version) else {
                return self.finish(.idle, Self.explain(found.reason))
            }
            self.finish(.available(version: version, bytes: max(0, found.size ?? 0)), nil)
        }
    }

    @discardableResult
    func download() -> Task<Void, Never>? {
        guard case .available = phase else { return nil }
        let offer = phase
        return start(.downloading(nil)) { backend in
            let result = try await backend.run(["stage", backend.root.path, backend.app.path]) { event in
                Task { @MainActor in self.observe(event) }
            }
            if result.state == "staged", let version = Self.version(result.version) {
                self.finish(.ready(version: version), nil)
            } else {
                self.finish(result.reason == "cancelled" || result.reason == "offline" ? offer : .idle, Self.explain(result.reason))
            }
        }
    }

    /// Find problems first, then hand over to the helper and quit.
    @discardableResult
    func replaceApp(_ action: Action, activity: NativeReadinessCheck) -> Task<Void, Never>? {
        guard !activity.isBusy else {
            message = Self.busyMessage
            return nil
        }
        let before = phase
        return start(.preparing) { backend in
            let paths = [backend.root.path, action.rawValue, backend.app.path]
            let ready = try await backend.run(["prepare"] + paths, { _ in })
            guard ready.state == "ready" else { return self.finish(before, Self.explain(ready.reason)) }
            // A review may have started while the update was being checked.
            guard !activity.isBusy else { return self.finish(before, Self.busyMessage) }
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            try backend.startHelper(["run"] + paths + [token])
            self.finish(.quitting, "MediaGrabber will quit, then reopen.")
            self.quit()
        }
    }

    func cancel() { if canCancel { work?.cancel() } }

    /// Refreshes what the Updates tab offers without contacting GitHub.
    @discardableResult
    func refresh() -> Task<Void, Never>? {
        guard let backend, work == nil, phase == .idle, InstallRecord.exists(in: backend.root) else { return nil }
        return Task {
            guard let report = try? await backend.run(["recover", backend.root.path], { _ in }), work == nil else { return }
            apply(report)
        }
    }

    static let busyMessage = "Finish or discard the active review, download or conversion first. Nothing was changed."

    private func start(_ first: Phase, _ operation: @escaping @MainActor (UpdateBackend) async throws -> Void) -> Task<Void, Never>? {
        guard let backend, work == nil else { return nil }
        let before = phase
        phase = first
        message = nil
        let task = Task { @MainActor in
            defer { work = nil }
            do { try await operation(backend) }
            catch is CancellationError { finish(before, Self.explain("cancelled")) }
            catch { finish(before, "The updater didn’t respond. Nothing was changed.") }
        }
        work = task
        return task
    }

    private func finish(_ next: Phase, _ text: String?) {
        phase = next
        message = text
    }

    private func observe(_ event: UpdateReport) {
        guard case .downloading = phase else { return }
        if event.progress == "verifying" { phase = .verifying }
        else if let done = event.downloaded, let total = event.total, total > 0 {
            phase = .downloading(min(1, max(0, Double(done) / Double(total))))
        }
    }

    private func apply(_ report: UpdateReport) {
        previousVersion = Self.version(report.previous)
        if phase == .idle, let staged = Self.version(report.staged),
           let installed = backend?.installedVersion, staged.compare(installed, options: .numeric) == .orderedDescending {
            phase = .ready(version: staged)
        }
    }

    private func show(_ report: UpdateReport, token: String) {
        apply(report)
        guard defaults.string(forKey: Self.seenKey) != token else { return }
        switch report.state {
        case "confirmed", "installed":
            message = Self.version(report.to).map { "MediaGrabber is now version \($0)." }
        case "failed", "rolled_back", "needs_attention":
            let text = Self.explain(report.state == "needs_attention" ? "needs_attention" : report.reason)
            message = text
            notice = text
        default: return
        }
        defaults.set(token, forKey: Self.seenKey)
    }

    static func version(_ value: String?) -> String? {
        guard let value, value.range(of: "^[0-9]{1,4}(\\.[0-9]{1,4}){2}$", options: .regularExpression) != nil else { return nil }
        return value
    }

    static func explain(_ reason: String?) -> String {
        switch reason {
        case "current": return "You have the latest version."
        case "no_release": return "No update has been published yet."
        case "rate_limited": return "GitHub is limiting requests. Try again later."
        case "offline": return "GitHub couldn’t be reached. Check your connection and try again."
        case "incompatible": return "The new version needs a newer macOS or a different Mac."
        case "cancelled": return "Cancelled. Nothing was changed."
        case "disk_full": return "There isn’t enough free space for the update. Nothing was changed."
        case "storage": return "The update couldn’t be saved on this Mac. Nothing was changed."
        case "invalid_release", "changed", "invalid_app": return "The update didn’t pass its safety checks, so it wasn’t installed."
        case "no_key": return "This copy can’t check who published an update, so it won’t install one."
        case "untrusted": return "The update wasn’t signed by MediaGrabber’s publisher, so it wasn’t installed."
        case "not_downloaded": return "The downloaded update is no longer available. Check for updates again."
        case "no_previous": return "The previous version is no longer available."
        case "translocated": return "Move MediaGrabber to your Applications folder, open it from there, then update."
        case "permission": return "macOS didn’t allow MediaGrabber to be replaced. Move it to a folder you can change, or allow it under Privacy & Security > App Management."
        case "unsupported_volume": return "This drive can’t replace an app safely. Move MediaGrabber to your Applications folder, then update."
        case "still_running": return "MediaGrabber was still open, so it wasn’t updated. Close every window and try again."
        case "did_not_open": return "The new version didn’t open, so your previous version was put back."
        case "interrupted": return "The last update was interrupted. MediaGrabber wasn’t changed."
        case "busy": return "Another update is already running."
        case "needs_attention": return "The last update couldn’t be finished or undone. Both copies were kept in the app’s folder."
        default: return "The update couldn’t be finished. Your current version still works."
        }
    }
}

/// The part of the updater's record this app needs while it opens.
struct InstallRecord: Decodable {
    let token: String
    let status: String
    let to: String

    static func url(in root: URL) -> URL { root.appendingPathComponent("install.json") }
    static func exists(in root: URL) -> Bool {
        ["install.json", "staged.json"].contains {
            FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
        }
    }

    static func read(in root: URL) -> Self? {
        guard let handle = try? FileHandle(forReadingFrom: url(in: root)) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16_385), data.count <= 16_384,
              let record = try? JSONDecoder().decode(Self.self, from: data),
              record.token.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil else { return nil }
        return record
    }

    func confirm(version: String, in root: URL) {
        guard status == "installed", to == version else { return }
        FileManager.default.createFile(atPath: root.appendingPathComponent("opened-\(token)").path, contents: Data())
    }
}

extension AppUpdater {
    /// Only a complete app that carries its own worker can replace itself.
    static func bundled() -> AppUpdater {
        #if DEBUG
        if CommandLine.arguments.contains("--native-window-smoke") { return AppUpdater(backend: nil) }
        #endif
        let app = Bundle.main.bundleURL
        guard app.pathExtension == "app",
              Bundle.main.object(forInfoDictionaryKey: "MediaGrabberMediaPackaging") as? String == "embedded-worker",
              let version = version(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String),
              let worker = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("MediaGrabberWorker"),
              FileManager.default.isExecutableFile(atPath: worker.path),
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return AppUpdater(backend: nil)
        }
        return AppUpdater(backend: .process(worker: worker, arguments: [], root: updateFolder(for: app, support: support),
                                            app: app, version: version))
    }

    /// Someone who keeps the app on another drive should not lose space on the
    /// Mac's own drive to an update, so its files stay beside the app.
    static func updateFolder(for app: URL, support: URL,
                             volume: (URL) -> Int32? = AppUpdater.volume) -> URL {
        let parent = app.deletingLastPathComponent()
        if let there = volume(parent), let here = volume(support), there != here,
           FileManager.default.isWritableFile(atPath: parent.path) {
            return parent.appendingPathComponent(".MediaGrabber Updates", isDirectory: true)
        }
        return support.appendingPathComponent("MediaGrabber/AppUpdates", isDirectory: true)
    }

    nonisolated static func volume(_ url: URL) -> Int32? {
        var info = stat()
        return stat(url.path, &info) == 0 ? info.st_dev : nil
    }
}

extension UpdateBackend {
    /// `arguments` come before the update command, for running from source.
    static func process(worker: URL, arguments prefix: [String], root: URL, app: URL, version: String,
                        environment extra: [String: String] = [:]) -> Self {
        var environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "MEDIAGRABBER_APP_UPDATE": "1",
                           "PYINSTALLER_RESET_ENVIRONMENT": "1",
                           "HOME": FileManager.default.homeDirectoryForCurrentUser.path]
        // Keep an isolated test home when the helper reopens the app.
        if let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] { environment["CFFIXED_USER_HOME"] = home }
        environment.merge(extra) { $1 }
        let settings = environment
        return Self(root: root, app: app, installedVersion: version, run: { arguments, progress in
            try await execute(worker, prefix + ["--app-update"] + arguments, settings, progress)
        }, startHelper: { arguments in
            let helper = Process()
            helper.executableURL = root.appendingPathComponent("MediaGrabberUpdater")
            helper.arguments = prefix + ["--app-update"] + arguments
            helper.environment = settings
            helper.currentDirectoryURL = root
            helper.standardInput = FileHandle.nullDevice
            helper.standardOutput = FileHandle.nullDevice
            helper.standardError = FileHandle.nullDevice
            try helper.run()
        })
    }

    private static func execute(_ worker: URL, _ arguments: [String], _ environment: [String: String],
                                _ progress: @escaping @Sendable (UpdateReport) -> Void) async throws -> UpdateReport {
        try Task.checkCancellation()
        let process = Process()
        let output = Pipe()
        let owner = NativeLocalConversion.OwnerPipe()
        defer { owner.close() }
        process.executableURL = worker
        process.arguments = arguments
        process.environment = environment
        process.standardInput = owner.input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // Closing the pipe asks the worker to stop; it then reports "cancelled".
        let result: UpdateReport? = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                do { try owner.launch(process) }
                catch { return continuation.resume(throwing: Failure.unavailable) }
                try? output.fileHandleForWriting.close()
                DispatchQueue.global(qos: .userInitiated).async {
                    let last = readReports(output.fileHandleForReading, progress)
                    process.waitUntilExit()
                    continuation.resume(returning: last)
                }
            }
        } onCancel: { owner.close() }
        guard let result else { throw Failure.unavailable }
        return result
    }

    /// Returns the report with a final state. Oversized or unreadable lines are ignored.
    private static func readReports(_ handle: FileHandle, _ progress: (UpdateReport) -> Void) -> UpdateReport? {
        var buffer = Data()
        var final: UpdateReport?
        while let chunk = try? handle.read(upToCount: 4096), !chunk.isEmpty {
            buffer.append(chunk)
            while let end = buffer.firstIndex(of: 10) {
                let line = buffer[buffer.startIndex..<end]
                buffer = Data(buffer[buffer.index(after: end)...])
                guard let report = try? JSONDecoder().decode(UpdateReport.self, from: Data(line)) else { continue }
                if report.state != nil { final = report } else { progress(report) }
            }
            if buffer.count > 65_536 { buffer.removeAll() }
        }
        return final
    }
}
