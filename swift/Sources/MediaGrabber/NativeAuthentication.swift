import Foundation
import MorganBackendClient

/// Per-preview authentication selection. Browser access is delegated to the
/// worker's existing yt-dlp integration; Swift never opens a browser profile.
struct NativeAuthentication: Equatable, Sendable {
    enum ReviewAccess: Equatable, Sendable {
        case publicSession, browserSession, cookieExport, unknown

        init(workerValue: String) {
            switch workerValue {
            case "None": self = .publicSession
            case "Browser Cookies": self = .browserSession
            case "Imported cookies.txt": self = .cookieExport
            default: self = .unknown
            }
        }

        var message: String {
            switch self {
            case .publicSession: return "This review did not use browser or imported cookies."
            case .browserSession: return "This review used browser cookies. Any download started from it uses the same authentication choice."
            case .cookieExport: return "This review used the selected cookie export. Any download started from it uses the same authentication choice."
            case .unknown: return "The worker did not report a recognized authentication mode for this review."
            }
        }
    }

    enum Browser: String, CaseIterable, Sendable {
        case chrome = "Chrome", chromium = "Chromium", edge = "Edge", firefox = "Firefox", safari = "Safari"
    }

    var allowBrowserSession = false
    var browser = Browser.chrome
    var importedFile: URL? = nil

    func apply(to configuration: inout AnalysisConfiguration) {
        let file = importedFile.flatMap { url in
            url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost") &&
                url.path.hasPrefix("/") && !url.path.utf8.contains(0) ? url.path : nil
        }
        configuration.authenticationMode = file != nil ? "Imported cookies.txt" : (allowBrowserSession ? "Browser Cookies" : "None")
        configuration.cookiesBrowser = file == nil && allowBrowserSession ? browser.rawValue : nil
        configuration.browserProfile = nil
        configuration.cookiesFile = file
    }
}
