import Foundation
import XCTest
@testable import MediaGrabber

@MainActor
final class AppUpdaterTests: XCTestCase {
    /// Records commands and answers with made-up results.
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String: UpdateReport]
        private var log: [[String]] = []
        var progress: [UpdateReport] = []
        var hold = false
        init(_ answers: [String: UpdateReport]) { self.answers = answers }
        var commands: [[String]] { lock.lock(); defer { lock.unlock() }; return log }
        func answer(_ command: String, _ report: UpdateReport) { lock.lock(); answers[command] = report; lock.unlock() }
        private func record(_ arguments: [String]) -> UpdateReport? {
            lock.lock(); defer { lock.unlock() }
            log.append(arguments)
            return answers[arguments[0]]
        }
        func backend(_ root: URL, version: String = "0.1.0") -> UpdateBackend {
            UpdateBackend(root: root, app: URL(fileURLWithPath: "/Fixture/MediaGrabber.app"), installedVersion: version,
                run: { arguments, progress in
                    let report = self.record(arguments)
                    self.progress.forEach(progress)
                    if self.hold { try await Task.sleep(nanoseconds: 20_000_000_000) }
                    guard let report else { throw UpdateBackend.Failure.unavailable }
                    return report
                }, startHelper: { _ = self.record(["helper"] + $0) })
        }
    }

    private var root: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mediagrabber-updater-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "mediagrabber-updater-\(UUID())"
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }

    private func updater(_ script: Script, version: String = "0.1.0", quit: @escaping @MainActor () -> Void = {}) -> AppUpdater {
        AppUpdater(backend: script.backend(root, version: version), defaults: defaults, quit: quit)
    }

    func testNothingRunsUntilAsked() async {
        let script = Script([:])
        let updater = updater(script)
        XCTAssertNil(updater.applicationOpened())
        XCTAssertNil(updater.refresh())
        XCTAssertNil(updater.download())
        XCTAssertEqual(script.commands, [])
        XCTAssertEqual(updater.phase, .idle)
    }

    func testCheckDownloadThenInstallQuitsOnlyAfterTheHelperStarts() async throws {
        let script = Script(["check": .init(state: "available", version: "0.2.0", size: 1000),
                             "stage": .init(state: "staged", version: "0.2.0"),
                             "prepare": .init(state: "ready", version: "0.2.0")])
        var commandsAtQuit: [String] = []
        let updater = updater(script) { commandsAtQuit = script.commands.map { $0[0] } }
        await updater.check()?.value
        XCTAssertEqual(updater.phase, .available(version: "0.2.0", bytes: 1000))
        await updater.download()?.value
        XCTAssertEqual(updater.phase, .ready(version: "0.2.0"))
        await updater.replaceApp(.install, activity: NativeReadinessCheck())?.value
        XCTAssertEqual(commandsAtQuit, ["check", "stage", "prepare", "helper"])
        let helper = try XCTUnwrap(script.commands.last)
        XCTAssertEqual(Array(helper.prefix(5)), ["helper", "run", root.path, "install", "/Fixture/MediaGrabber.app"])
        XCTAssertNotNil(helper.last?.range(of: "^[0-9a-f]{32}$", options: .regularExpression))
        XCTAssertEqual(updater.phase, .quitting)
    }

    func testActiveWorkInAnyWindowBlocksInstalling() async {
        let script = Script(["prepare": .init(state: "ready", version: "0.2.0")])
        var quits = 0
        let updater = updater(script) { quits += 1 }
        let activity = NativeReadinessCheck()
        XCTAssertTrue(activity.beginReview())
        XCTAssertNil(updater.replaceApp(.install, activity: activity))
        activity.endReview()
        activity.beginConversion()
        XCTAssertNil(updater.replaceApp(.install, activity: activity))
        activity.endConversion()
        XCTAssertEqual(script.commands, [])

        // Work that starts while the update is being checked also wins.
        let task = updater.replaceApp(.install, activity: activity)
        XCTAssertTrue(activity.beginReview())
        await task?.value
        XCTAssertEqual(script.commands.map { $0[0] }, ["prepare"])
        XCTAssertEqual(quits, 0)
        XCTAssertEqual(updater.message, AppUpdater.busyMessage)
    }

    func testProblemsKeepTheAppOpenAndExplainThemselves() async {
        let script = Script(["check": .init(state: "failed", reason: "current")])
        var quits = 0
        let updater = updater(script) { quits += 1 }
        await updater.check()?.value
        XCTAssertEqual(updater.message, "You have the latest version.")
        for reason in ["translocated", "permission", "unsupported_volume", "changed", "private detail"] {
            script.answer("prepare", .init(state: "failed", reason: reason))
            await updater.replaceApp(.install, activity: NativeReadinessCheck())?.value
            XCTAssertEqual(updater.message, AppUpdater.explain(reason))
            XCTAssertFalse(updater.message?.contains("private detail") ?? true)
        }
        script.answer("check", .init(state: "available", version: "../../0.2.0"))
        await updater.check()?.value
        XCTAssertEqual(updater.phase, .idle, "A malformed version is never offered")
        XCTAssertEqual(quits, 0)
    }

    func testCancellingADownloadReturnsToTheOffer() async {
        let script = Script(["check": .init(state: "available", version: "0.2.0", size: 10)])
        let updater = updater(script)
        await updater.check()?.value
        script.hold = true
        let task = updater.download()
        XCTAssertNil(updater.check(), "One update task runs at a time")
        updater.cancel()
        await task?.value
        XCTAssertEqual(updater.phase, .available(version: "0.2.0", bytes: 10))
        XCTAssertEqual(updater.message, "Cancelled. Nothing was changed.")
    }

    func testOpeningConfirmsOnlyTheMatchingInstalledVersion() async throws {
        let token = String(repeating: "a", count: 32)
        let marker = root.appendingPathComponent("opened-\(token)")
        for (status, to, expected) in [("installed", "0.2.0", true), ("installed", "0.3.0", false), ("replacing", "0.2.0", false)] {
            try? FileManager.default.removeItem(at: marker)
            try write(["token": token, "status": status, "to": to])
            updater(Script(["recover": .init(state: "in_progress")]), version: "0.2.0").applicationOpened(settleAfter: 0)
            XCTAssertEqual(FileManager.default.fileExists(atPath: marker.path), expected, "\(status) \(to)")
        }
        try write(["token": "../../escape", "status": "installed", "to": "0.2.0"])
        XCTAssertNil(updater(Script([:]), version: "0.2.0").applicationOpened(settleAfter: 0))
    }

    func testAFailedUpdateIsExplainedOnceAfterReopening() async throws {
        try write(["token": String(repeating: "b", count: 32), "status": "rolled_back", "to": "0.2.0"])
        let script = Script(["recover": .init(state: "rolled_back", reason: "did_not_open", previous: "0.0.9", staged: "0.2.0")])
        let first = updater(script)
        await first.applicationOpened(settleAfter: 0)?.value
        XCTAssertEqual(first.notice, "The new version didn’t open, so your previous version was put back.")
        XCTAssertEqual(first.previousVersion, "0.0.9")
        XCTAssertEqual(first.phase, .ready(version: "0.2.0"))
        let second = updater(script)
        await second.applicationOpened(settleAfter: 0)?.value
        XCTAssertNil(second.notice)
    }

    func testAnOlderDownloadIsNotOfferedAgain() async throws {
        try write(["token": String(repeating: "c", count: 32), "status": "confirmed", "to": "0.10.0"])
        let updater = updater(Script(["recover": .init(state: "confirmed", to: "0.10.0", staged: "0.9.0")]), version: "0.10.0")
        await updater.refresh()?.value
        XCTAssertEqual(updater.phase, .idle)
        await updater.applicationOpened(settleAfter: 0)?.value
        XCTAssertEqual(updater.message, "MediaGrabber is now version 0.10.0.")
        XCTAssertNil(updater.notice)
    }

    func testAnAppOnAnotherDriveKeepsItsUpdateFilesThere() {
        let support = URL(fileURLWithPath: "/fixture/Support", isDirectory: true)
        let app = root.appendingPathComponent("MediaGrabber.app")
        let local = "/fixture/Support/MediaGrabber/AppUpdates"
        XCTAssertEqual(AppUpdater.updateFolder(for: app, support: support) { _ in 1 }.path, local)
        XCTAssertEqual(AppUpdater.updateFolder(for: app, support: support) { $0 == support ? 1 : 2 }.path,
                       root.appendingPathComponent(".MediaGrabber Updates").path)
        // An unreadable or read-only folder falls back to the usual place.
        XCTAssertEqual(AppUpdater.updateFolder(for: app, support: support) { $0 == support ? 1 : nil }.path, local)
        let missing = URL(fileURLWithPath: "/fixture/Missing/MediaGrabber.app")
        XCTAssertEqual(AppUpdater.updateFolder(for: missing, support: support) { $0 == support ? 1 : 2 }.path, local)
    }

    func testRealCommandReportsAReasonWithoutChangingAnything() async throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        let backend = UpdateBackend.process(worker: URL(fileURLWithPath: python),
            arguments: [source.appendingPathComponent("backend_worker_launcher.py").path], root: root,
            app: root.appendingPathComponent("Missing.app"), version: "0.1.0",
            environment: ["PYTHONPATH": source.appendingPathComponent("src").path, "PYTHONDONTWRITEBYTECODE": "1"])
        let updater = AppUpdater(backend: backend, defaults: defaults) { XCTFail("Nothing to install") }
        await updater.replaceApp(.install, activity: NativeReadinessCheck())?.value
        XCTAssertEqual(updater.message, AppUpdater.explain("not_mediagrabber"))
        let recovered = try await backend.run(["recover", root.path], { _ in })
        XCTAssertEqual(recovered.state, "idle")
    }

    private func write(_ record: [String: String]) throws {
        try JSONSerialization.data(withJSONObject: record).write(to: InstallRecord.url(in: root))
    }
}
