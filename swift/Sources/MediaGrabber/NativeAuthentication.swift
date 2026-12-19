import Foundation
import MorganBackendClient

/// Per-preview authentication selection. Browser access is delegated to the
/// worker's existing yt-dlp integration; Swift never opens a browser profile.
struct NativeAuthentication: Equatable, Sendable {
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
