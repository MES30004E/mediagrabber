import MorganBackendClient

/// Per-preview authentication selection. Browser access is delegated to the
/// worker's existing yt-dlp integration; Swift never opens a browser profile.
struct NativeAuthentication: Equatable, Sendable {
    enum Browser: String, CaseIterable, Sendable {
        case chrome = "Chrome", chromium = "Chromium", edge = "Edge", firefox = "Firefox", safari = "Safari"
    }

    var allowBrowserSession = false
    var browser = Browser.chrome

    func apply(to configuration: inout AnalysisConfiguration) {
        configuration.authenticationMode = allowBrowserSession ? "Browser Cookies" : "None"
        configuration.cookiesBrowser = allowBrowserSession ? browser.rawValue : nil
        configuration.browserProfile = nil
        configuration.cookiesFile = nil
    }
}
