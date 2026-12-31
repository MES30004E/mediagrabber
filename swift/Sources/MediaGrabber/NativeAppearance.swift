import AppKit
import SwiftUI

enum NativeAppearance: String, CaseIterable {
    case system, light, dark

    init(savedValue: String) {
        self = Self(rawValue: savedValue) ?? .system
    }

    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var appearanceName: NSAppearance.Name? {
        switch self {
        case .system: return nil
        case .light: return .aqua
        case .dark: return .darkAqua
        }
    }

    @MainActor
    func apply() {
        let name = appearanceName
        guard NSApplication.shared.appearance?.name != name else { return }
        NSApplication.shared.appearance = name.flatMap { NSAppearance(named: $0) }
    }
}

@MainActor
struct NativeSettings: View {
    @Binding var appearance: NativeAppearance
    @Binding var savedDownloadFolder: Data
    let readiness: NativeReadinessCheck
    let updater: AppUpdater
    let service: PreviewService?
    let transfersEnabled: Bool

    var body: some View {
        TabView {
            NativeGeneralSettings(appearance: $appearance, savedDownloadFolder: $savedDownloadFolder)
                .tabItem { Label("General", systemImage: "gear") }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Download Setup").font(.headline)
                    ReadinessControls(readiness: readiness, service: service, transfersEnabled: transfersEnabled)
                    Divider()
                    Text("Private media (optional)").font(.headline)
                    Text("For a private playlist or Watch Later, open Authentication in Download and choose an authorized session for that review. Public review does not require signing in.")
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .tabItem { Label("Setup", systemImage: "checkmark.circle") }
            UpdateSettings(updater: updater, activity: readiness)
                .tabItem { Label("Updates", systemImage: "arrow.down.app") }
        }
        .frame(width: 440, height: 365)
    }
}

private struct NativeGeneralSettings: View {
    @Binding var appearance: NativeAppearance
    @Binding var savedDownloadFolder: Data
    @State private var pickingFolder = false
    @State private var checkingFolder = false
    @State private var folderMessage: String?

    var body: some View {
        ScrollView { form }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let folder) = result, !checkingFolder else { return }
            checkingFolder = true
            folderMessage = nil
            Task { @MainActor in
                defer { checkingFolder = false }
                do {
                    savedDownloadFolder = try await Task.detached(priority: .utility) {
                        try TransferDestination.DefaultFolder.select(folder).savedData()
                    }.value
                } catch {
                    folderMessage = "That folder couldn’t be verified. The default was not changed."
                }
            }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("General").font(.headline)
            Picker("Appearance", selection: $appearance) {
                ForEach(NativeAppearance.allCases, id: \.self) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)
            Text("System follows your Mac’s appearance. Light and Dark apply only to MediaGrabber.")
                .font(.callout)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            Text("Downloads").font(.headline)
            if let folder = TransferDestination.DefaultFolder.restore(savedDownloadFolder) {
                Text(folder.displayPath)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(folder.displayPath)
            } else {
                Text("Ask where to save each download.").foregroundColor(.secondary)
            }
            HStack {
                Button("Choose Default Folder…") { pickingFolder = true }
                if !savedDownloadFolder.isEmpty {
                    Button("Clear Default") {
                        savedDownloadFolder = Data()
                        folderMessage = nil
                    }
                }
            }
            .disabled(checkingFolder)
            if checkingFolder { ProgressView("Checking folder…") }
            if let folderMessage { Text(folderMessage).foregroundColor(.secondary) }
            Text("You can use this folder or choose another for each download. Nothing starts until you confirm.")
                .font(.callout)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }
}
