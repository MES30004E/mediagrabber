import Foundation
import MorganBackendClient

/// Per-preview authentication selection. Browser access is delegated to the
/// worker's existing yt-dlp integration; Swift never opens a browser profile
/// or reads a saved Companion session.
struct NativeAuthentication: Equatable, Sendable {
    enum ReviewAccess: Equatable, Sendable {
        case publicSession, browserSession, cookieExport, savedCompanion, unknown

        init(workerValue: String) {
            switch workerValue {
            case "None": self = .publicSession
            case "Browser Cookies": self = .browserSession
            case "Imported cookies.txt": self = .cookieExport
            case "YouTube Companion": self = .savedCompanion
            default: self = .unknown
            }
        }

        var message: String {
            switch self {
            case .publicSession: return "This review did not use a signed-in session."
            case .browserSession: return "This review used browser cookies. Any download started from it uses the same authentication choice."
            case .cookieExport: return "This review used the selected cookie export. Any download started from it uses the same authentication choice."
            case .savedCompanion: return "This review used the saved YouTube Companion session. Downloads from it use the same authentication choice."
            case .unknown: return "The worker did not report a recognized authentication mode for this review."
            }
        }
    }

    enum Browser: String, CaseIterable, Sendable {
        case chrome = "Chrome", chromium = "Chromium", edge = "Edge", firefox = "Firefox", safari = "Safari"
    }

    var allowBrowserSession = false
    var browser = Browser.chrome {
        didSet { if browser != oldValue { profile = nil } } // Profiles belong to one browser.
    }
    /// Nil leaves the choice to yt-dlp, which reads the most recently used profile.
    var profile: BrowserSources.Profile? = nil
    var importedFile: URL? = nil
    /// Held in memory only. It never outlives its window or reaches settings.
    var keepForWindow = false
    private(set) var useSavedCompanion = false

    init(allowBrowserSession: Bool = false, browser: Browser = .chrome, importedFile: URL? = nil) {
        self.allowBrowserSession = allowBrowserSession
        self.browser = browser
        self.importedFile = importedFile
    }

    var usesAuthentication: Bool { allowBrowserSession || importedFile != nil || useSavedCompanion }

    mutating func clearChoice() {
        allowBrowserSession = false
        profile = nil
        importedFile = nil
        useSavedCompanion = false
        keepForWindow = false
    }

    /// A new review starts public unless this choice was explicitly kept.
    mutating func finishReview() {
        if !keepForWindow || !usesAuthentication { clearChoice() }
    }

    mutating func selectSavedCompanion() {
        clearChoice()
        useSavedCompanion = true
    }

    /// Names the choice without a file path.
    var summary: String? {
        if useSavedCompanion { return "the saved YouTube Companion session" }
        if let importedFile { return "the cookie export “\(importedFile.lastPathComponent)”" }
        guard allowBrowserSession else { return nil }
        guard browser != .safari else { return "Safari" }
        return "\(browser.rawValue), " + (profile.map { "profile “\($0.name)”" } ?? "most recently used profile")
    }

    func apply(to configuration: inout AnalysisConfiguration) {
        let file = importedFile.flatMap { url in
            url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost") &&
                url.path.hasPrefix("/") && !url.path.utf8.contains(0) ? url.path : nil
        }
        configuration.authenticationMode = useSavedCompanion ? "YouTube Companion" :
            (file != nil ? "Imported cookies.txt" : (allowBrowserSession ? "Browser Cookies" : "None"))
        configuration.cookiesBrowser = !useSavedCompanion && file == nil && allowBrowserSession ? browser.rawValue : nil
        configuration.browserProfile = configuration.cookiesBrowser == nil ? nil : profile?.id
        configuration.cookiesFile = useSavedCompanion ? nil : file
    }
}

/// The worker reports only one of these states, never account details.
enum SignInStatus: String, Sendable {
    case authenticated, reconnect, unconfirmed, unavailable
    case noCookies = "no_cookies", verificationRequired = "verification_required", rateLimited = "rate_limited"
    case providerRequired = "provider_required", profileMissing = "profile_missing"
    case cookiesUnavailable = "cookies_unavailable", sourceMissing = "source_missing"

    init(workerValue: String) { self = SignInStatus(rawValue: workerValue) ?? .unavailable }

    var message: String {
        switch self {
        case .authenticated: return "YouTube accepted this sign-in. Private videos still depend on what the account can open."
        case .reconnect: return "YouTube didn’t accept this sign-in. Sign in again at the source, then check again."
        case .noCookies: return "No current YouTube sign-in was found here. Sign in to YouTube there first, or choose another profile."
        case .unconfirmed: return "The cookies were read, but YouTube didn’t confirm that you’re signed in."
        case .verificationRequired: return "YouTube wants extra verification. Complete it in your browser, then check again."
        case .rateLimited: return "YouTube is limiting requests. Wait before trying again."
        case .providerRequired: return "YouTube asked for a token this check can’t provide. The sign-in is unconfirmed."
        case .profileMissing: return "That browser profile or its cookies couldn’t be found. Choose another profile."
        case .cookiesUnavailable: return "The cookies couldn’t be read. Check macOS permissions, or close the browser and try again."
        case .sourceMissing: return "This sign-in is missing, expired or invalid. Choose it again or use another method."
        case .unavailable: return "The sign-in couldn’t be checked. Check your connection and try again."
        }
    }
}
