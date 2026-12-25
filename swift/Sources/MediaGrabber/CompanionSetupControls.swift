import AppKit
import SwiftUI

struct CompanionSetupControls: View {
    let helper: URL
    let extensionFolder: URL
    @State private var confirming = false
    @State private var registering = false
    @State private var status: String?
    @State private var confirmingCapture = false
    @State private var confirmingDisconnect = false
    @State private var captureBusy = false
    @State private var captureID: UUID?

    private struct CaptureResult: Decodable {
        let status: String
        let operation: UUID?
    }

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
            if captureID != nil {
                Button("Cancel Capture") { cancelCapture() }.disabled(captureBusy)
            } else {
                Button("Start YouTube Capture…") { confirmingCapture = true }
                    .disabled(captureBusy || registering)
                    .confirmationDialog("Allow one YouTube session capture?", isPresented: $confirmingCapture, titleVisibility: .visible) {
                        Button("Start Capture") { startCapture() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("You have five minutes to approve capture in the Companion extension in Chrome Incognito. An approved session is saved in Keychain.")
                    }
            }
            Button("Disconnect Saved Session…") { confirmingDisconnect = true }
                .disabled(captureBusy || registering)
                .confirmationDialog("Disconnect the saved YouTube session?", isPresented: $confirmingDisconnect, titleVisibility: .visible) {
                    Button("Disconnect Session", role: .destructive) { disconnect() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This removes the saved session used by both MediaGrabber versions and ends any pending capture. It does not sign you out in Chrome or remove the extension.")
                }
            if let status { Text(status).foregroundColor(.secondary) }
        }
        .confirmationDialog("Register the Companion helper for this account?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Register Helper") { register() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This updates only MediaGrabber’s user-level Chrome registration. It does not install the extension, authorize a capture, or read saved cookies.")
        }
        .task(id: captureID) { @MainActor in
            guard let id = captureID else { return }
            while !Task.isCancelled, captureID == id {
                if !captureBusy {
                    let result = await captureCommand("status", id: id)
                    guard !Task.isCancelled, captureID == id else { return }
                    if !captureBusy { applyCaptureResult(result?.status, cancelling: false) }
                }
                do { try await Task.sleep(nanoseconds: 2_000_000_000) }
                catch { return }
            }
        }
    }

    private func startCapture() {
        guard !captureBusy, captureID == nil else { return }
        captureBusy = true
        Task { @MainActor in
            defer { captureBusy = false }
            let result = await captureCommand("begin")
            if result?.status == "started", let id = result?.operation {
                captureID = id
                status = "Open YouTube in Chrome Incognito, sign in, then approve capture in Companion."
            } else if result?.status == "busy" {
                status = "Another capture is active. Finish it or wait for it to expire."
            } else {
                status = "Couldn’t start capture. Check Companion setup and try again."
            }
        }
    }

    private func cancelCapture() {
        guard let id = captureID, !captureBusy else { return }
        captureBusy = true
        Task { @MainActor in
            defer { captureBusy = false }
            let result = await captureCommand("cancel", id: id)
            guard captureID == id else { return }
            applyCaptureResult(result?.status, cancelling: true)
        }
    }

    private func disconnect() {
        guard !captureBusy, !registering else { return }
        captureBusy = true
        Task { @MainActor in
            defer { captureBusy = false }
            let result = await captureCommand("disconnect")
            switch result?.status {
            case "disconnected":
                captureID = nil
                status = "Saved session removed. Chrome and its extension were not changed."
            case "busy":
                status = "Companion is busy. Finish any pending Keychain prompt and try again."
            default:
                status = "Couldn’t confirm that the saved session was removed. Check Keychain access and try again."
            }
        }
    }

    private func applyCaptureResult(_ result: String?, cancelling: Bool) {
        switch result {
        case "waiting": status = "Open YouTube in Chrome Incognito, sign in, then approve capture in Companion."
        case "extension_ready": status = "Companion is ready in Incognito. Approve the capture in the extension."
        case "busy": status = "Companion is busy. If macOS is asking for Keychain access, respond there."
        case "imported":
            captureID = nil
            status = "Session saved. Select Use saved YouTube Companion session for an authorized review. Access has not been verified."
        case "storage_failed":
            captureID = nil
            status = "The session couldn’t be saved. Check Keychain access and start a new capture."
        case "cancelled", "expired":
            captureID = nil
            status = result == "cancelled" ? "Capture cancelled." : "Capture expired or is no longer active."
        default:
            status = cancelling ? "Couldn’t confirm cancellation. The capture expires automatically." :
                "Can’t read capture status. You can cancel or let it expire."
        }
    }

    private func captureCommand(_ action: String, id: UUID? = nil) async -> CaptureResult? {
        let child = Process()
        let output = Pipe()
        child.executableURL = helper
        child.arguments = ["--native-capture", action] + (id.map { [$0.uuidString.lowercased()] } ?? [])
        child.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                             "PATH": "/usr/bin:/bin", "PYINSTALLER_RESET_ENVIRONMENT": "1"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        let data: Data? = await withCheckedContinuation { continuation in
            child.terminationHandler = { process in
                try? output.fileHandleForWriting.close()
                let response = process.terminationStatus == 0 ? try? output.fileHandleForReading.read(upToCount: 257) : nil
                continuation.resume(returning: response)
            }
            do { try child.run() }
            catch { continuation.resume(returning: nil) }
        }
        guard let data, data.count <= 256 else { return nil }
        return try? JSONDecoder().decode(CaptureResult.self, from: data)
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
