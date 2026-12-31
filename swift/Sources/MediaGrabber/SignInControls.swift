import MorganBackendClient
import SwiftUI

/// Chooses how one review signs in. Cookies stay with the worker; this view
/// only ever holds browser names, profile names and a file reference.
struct SignInControls: View {
    @Binding var authentication: NativeAuthentication
    @Binding var choosingCookieExport: Bool
    let service: PreviewService?
    let connection: NativeConnection
    let reviewActive: Bool
    @State private var sources: [BrowserSources.Browser]?
    @State private var sourcesUnavailable = false
    @State private var check: Task<Void, Never>?
    @State private var checkID: UUID?
    @State private var result: SignInStatus?

    private var profiles: [BrowserSources.Profile] {
        sources?.first { $0.name == authentication.browser.rawValue }?.profiles ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Use a signed-in browser", isOn: Binding(
                get: { authentication.allowBrowserSession },
                set: { enabled in
                    authentication.clearChoice()
                    authentication.allowBrowserSession = enabled
                }))
            if authentication.allowBrowserSession { browserChoice }
            HStack {
                Button("Choose Cookie Export…") { choosingCookieExport = true }
                if let file = authentication.importedFile {
                    Text(file.lastPathComponent).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                    Button("Clear") { authentication.clearChoice() }
                }
            }
            if authentication.importedFile != nil {
                Text("Use only an export from your own authorized session. The worker reads it without changing it.")
                    .foregroundColor(.secondary)
            }
            Toggle("Use saved YouTube Companion session", isOn: Binding(
                get: { authentication.useSavedCompanion },
                set: { enabled in
                    if enabled { authentication.selectSavedCompanion() }
                    else { authentication.clearChoice() }
                }))
            if authentication.useSavedCompanion {
                Text("Use HTTPS YouTube links or Watch Later. This uses an existing secure session; it does not set up Companion or sign you in.")
                    .foregroundColor(.secondary)
            }
            if authentication.usesAuthentication { signInOptions }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: authentication.allowBrowserSession) { await loadSources() }
        .onChange(of: authentication) { _ in stopCheck() }
        .onChange(of: connection) { _ in stopCheck() }
        .onChange(of: reviewActive) { _ in stopCheck() }
        .onDisappear { stopCheck() }
    }

    @ViewBuilder private var browserChoice: some View {
        Picker("Browser", selection: $authentication.browser) {
            ForEach(NativeAuthentication.Browser.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        if !profiles.isEmpty {
            Picker("Profile", selection: $authentication.profile) {
                Text("Most recently used").tag(BrowserSources.Profile?.none)
                ForEach(profiles, id: \.id) { profile in
                    Text(Self.label(profile, among: profiles)).tag(Optional(profile))
                }
            }
        } else if let sources, !sources.contains(where: { $0.name == authentication.browser.rawValue }) {
            Text("\(authentication.browser.rawValue) wasn’t found on this Mac.").foregroundColor(.secondary)
        } else if sourcesUnavailable && authentication.browser != .safari {
            Text("Profiles couldn’t be listed. The most recently used profile will be read.").foregroundColor(.secondary)
        }
        Text("Only use a browser session you’re authorized to access. macOS may ask for permission.")
            .foregroundColor(.secondary)
    }

    @ViewBuilder private var signInOptions: some View {
        Toggle("Keep using this sign-in in this window", isOn: $authentication.keepForWindow)
        Text(authentication.keepForWindow
            ? "Every review in this window uses this sign-in until you turn it off or close the window. It isn’t saved."
            : "Used for the next review only. It isn’t saved.")
            .foregroundColor(.secondary)
        HStack {
            if check == nil {
                Button("Check YouTube Sign-In") { startCheck() }
                    .disabled(service == nil || connection.configuration == nil || reviewActive)
            } else {
                ProgressView().controlSize(.small)
                Text("Checking with YouTube…").foregroundColor(.secondary)
                Button("Cancel Check") { stopCheck() }
            }
        }
        if let result {
            Text(result.message)
                .foregroundColor(.secondary)
                .accessibilityIdentifier("sign-in-check-result")
        }
    }

    /// Two profiles can share a display name, so tell them apart by folder.
    static func label(_ profile: BrowserSources.Profile, among profiles: [BrowserSources.Profile]) -> String {
        guard profiles.filter({ $0.name == profile.name }).count > 1 else { return profile.name }
        return "\(profile.name) (\((profile.id as NSString).lastPathComponent))"
    }

    private func loadSources() async {
        guard authentication.allowBrowserSession, sources == nil, let service else { return }
        sourcesUnavailable = false
        do {
            let found = try await service.browserSources()
            try Task.checkCancellation()
            sources = found
        } catch {
            if !Task.isCancelled { sourcesUnavailable = true }
        }
    }

    private func startCheck() {
        guard check == nil, !reviewActive, let service, let route = connection.configuration else { return }
        let choice = authentication
        let id = UUID()
        checkID = id
        result = nil
        check = Task { @MainActor in
            let scoped = choice.importedFile?.startAccessingSecurityScopedResource() ?? false
            defer { if scoped { choice.importedFile?.stopAccessingSecurityScopedResource() } }
            let status = (try? await service.using(route, authentication: choice).checkSignIn()) ?? .unavailable
            // A changed choice or route already discarded this check.
            guard checkID == id else { return }
            result = status
            check = nil
            checkID = nil
        }
    }

    private func stopCheck() {
        check?.cancel()
        check = nil
        checkID = nil
        result = nil
    }
}
