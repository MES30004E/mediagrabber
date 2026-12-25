import AppKit
import SwiftUI

struct CompanionSetupControls: View {
    let helper: URL
    let extensionFolder: URL
    @State private var confirming = false
    @State private var registering = false
    @State private var status: String?

    static func bundled(in bundle: Bundle = .main) -> Self? {
        guard let binaries = bundle.executableURL?.deletingLastPathComponent(),
              let resources = bundle.resourceURL else { return nil }
        let helper = binaries.appendingPathComponent("MediaGrabberCompanionHost")
        let extensionFolder = resources.appendingPathComponent("companion/chrome", isDirectory: true)
        guard let info = try? helper.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              FileManager.default.isExecutableFile(atPath: helper.path),
              (try? extensionFolder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
        return Self(helper: helper, extensionFolder: extensionFolder)
    }

    var body: some View {
        DisclosureGroup("Set Up YouTube Companion") {
            Text("Register the helper for your macOS account. Then open chrome://extensions in Chrome, choose Load unpacked, and select the Companion folder. Chrome controls installation and Allow in Incognito.")
                .foregroundColor(.secondary)
            HStack {
                Button("Register Chrome Helper…") { confirming = true }
                    .disabled(registering)
                Button("Show Companion Folder") { NSWorkspace.shared.activateFileViewerSelecting([extensionFolder]) }
            }
            if registering { ProgressView("Registering helper…") }
            if let status { Text(status).foregroundColor(.secondary) }
        }
        .confirmationDialog("Register the Companion helper for this account?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Register Helper") { register() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This updates only MediaGrabber’s user-level Chrome registration. It does not install the extension, authorize a capture, or read saved cookies.")
        }
    }

    private func register() {
        guard !registering else { return }
        registering = true
        status = nil
        Task { @MainActor in
            defer { registering = false }
            let process = Process()
            process.executableURL = helper
            process.arguments = ["--register-native-companion"]
            process.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                                   "PATH": "/usr/bin:/bin", "PYINSTALLER_RESET_ENVIRONMENT": "1"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let success: Bool = await withCheckedContinuation { result in
                process.terminationHandler = { child in result.resume(returning: child.terminationStatus == 0) }
                do { try process.run() }
                catch { result.resume(returning: false) }
            }
            status = success
                ? "Helper registered. Load the extension in Chrome. This has not connected or verified a YouTube session."
                : "Helper registration failed. Check the app’s location and any existing Chrome registration."
        }
    }
}
