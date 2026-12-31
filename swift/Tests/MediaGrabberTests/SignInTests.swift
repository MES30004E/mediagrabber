import Foundation
import MorganBackendClient
import XCTest
@testable import MediaGrabber

final class SignInTests: XCTestCase {
    private let personal = BrowserSources.Profile(id: "Default", name: "Personal")
    private let work = BrowserSources.Profile(id: "Profile 2", name: "Work")

    func testOnlyTheChosenBrowsersProfileReachesTheWorker() {
        var config = AnalysisConfiguration()
        var choice = NativeAuthentication(allowBrowserSession: true)
        choice.profile = work
        choice.apply(to: &config)
        XCTAssertEqual(config.browserProfile, "Profile 2")
        XCTAssertEqual(choice.summary, "Chrome, profile “Work”")

        choice.browser = .chrome
        XCTAssertEqual(choice.profile, work, "Choosing the same browser keeps its profile")
        choice.browser = .edge
        XCTAssertNil(choice.profile, "A profile never carries over to another browser")
        choice.apply(to: &config)
        XCTAssertNil(config.browserProfile)
        XCTAssertEqual(choice.summary, "Edge, most recently used profile")

        choice.profile = personal
        choice.importedFile = URL(fileURLWithPath: "/private/fixture/export.txt")
        choice.apply(to: &config)
        XCTAssertNil(config.browserProfile, "A cookie export never travels with a browser profile")
        XCTAssertNil(config.cookiesBrowser)
        XCTAssertEqual(choice.summary?.contains("/private/fixture"), false)
    }

    func testSignInLastsOneReviewUnlessItIsKept() {
        var choice = NativeAuthentication(allowBrowserSession: true, browser: .firefox)
        choice.finishReview()
        XCTAssertEqual(choice, NativeAuthentication(browser: .firefox))

        choice.allowBrowserSession = true
        choice.profile = work
        choice.keepForWindow = true
        let kept = choice
        choice.finishReview()
        choice.finishReview()
        XCTAssertEqual(choice, kept)

        choice.clearChoice()
        XCTAssertFalse(choice.usesAuthentication)
        XCTAssertFalse(choice.keepForWindow)
        XCTAssertNil(choice.profile)

        // Choosing another method starts from a one-review choice again.
        choice = kept
        choice.selectSavedCompanion()
        XCTAssertFalse(choice.keepForWindow)
        choice.finishReview()
        XCTAssertNil(choice.summary)
    }

    func testUnknownCheckStatesAreNeverShownOrTreatedAsSignedIn() {
        XCTAssertEqual(SignInStatus(workerValue: "authenticated"), .authenticated)
        XCTAssertEqual(SignInStatus(workerValue: "no_cookies"), .noCookies)
        let unknown = SignInStatus(workerValue: "private detail")
        XCTAssertEqual(unknown, .unavailable)
        XCTAssertFalse(unknown.message.contains("private detail"))
    }

    @MainActor
    func testProfilesThatShareANameShowTheirFolder() {
        let twin = BrowserSources.Profile(id: "/fixture/Profiles/abc.work", name: "Work")
        XCTAssertEqual(SignInControls.label(work, among: [personal, work]), "Work")
        XCTAssertEqual(SignInControls.label(work, among: [work, twin]), "Work (Profile 2)")
        XCTAssertEqual(SignInControls.label(twin, among: [work, twin]), "Work (abc.work)")
    }

    func testWorkerListsProfilesAndChecksOnlyTheChosenSignIn() async throws {
        let service = try fixtureService()
        let sources = try await service.browserSources()
        XCTAssertEqual(sources, [.init(name: "Chrome", profiles: [personal, work]), .init(name: "Safari", profiles: [])])

        var choice = NativeAuthentication(allowBrowserSession: true)
        choice.profile = work
        let route = try XCTUnwrap(NativeConnection(mode: .socks, host: "127.0.0.1", port: "1080").configuration)
        let accepted = try await service.using(route, authentication: choice).checkSignIn()
        XCTAssertEqual(accepted, .authenticated)
        choice.profile = personal
        let rejected = try await service.using(route, authentication: choice).checkSignIn()
        XCTAssertEqual(rejected, .reconnect)
        do {
            _ = try await service.using(route, authentication: NativeAuthentication()).checkSignIn()
            XCTFail("A public review has no sign-in to check")
        } catch BackendError.authenticationRequired {
            XCTFail("An unsupported check is not a sign-in failure")
        } catch is BackendError {}
    }

    func testUnreadableCookiesAreReportedInsteadOfAPublicReview() async throws {
        var choice = NativeAuthentication()
        choice.importedFile = URL(fileURLWithPath: "/nonexistent/fixture-cookies.txt")
        let state = try await fixtureService().using(.init(mode: "Direct"), authentication: choice)
            .analyse([":ytwatchlater"])
        XCTAssertEqual(state.stage, .failed)
        XCTAssertEqual(state.failure, .operationFailed("auth.cookies_unavailable"))
        XCTAssertNil(state.reviewAccess)
    }

    private func fixtureService() throws -> PreviewService {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.appendingPathComponent("src").path
        environment["MEDIAGRABBER_FIXTURE_SIGN_IN"] = "1"
        return PreviewService(configuration: WorkerConfiguration(executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_subprocess_fixture.py").path],
            workingDirectory: root, environment: environment))
    }
}
