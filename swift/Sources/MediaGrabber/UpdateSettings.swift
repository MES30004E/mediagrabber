import SwiftUI

@MainActor
struct UpdateSettings: View {
    @ObservedObject var updater: AppUpdater
    @ObservedObject var activity: NativeReadinessCheck
    @State private var confirming: AppUpdater.Action?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Updates").font(.headline)
                if let backend = updater.backend {
                    Text("MediaGrabber \(backend.installedVersion)")
                    controls
                    if let message = updater.message {
                        Text(message).foregroundColor(.secondary)
                            .accessibilityIdentifier("update-message")
                    }
                    Text("MediaGrabber looks for updates only when you ask. It contacts GitHub over your Mac’s normal connection, not the proxy or Tor route chosen in Download.")
                        .font(.callout).foregroundColor(.secondary)
                    if let previous = updater.previousVersion { goBack(previous) }
                } else {
                    Text("This build can’t update itself.").foregroundColor(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .onAppear { updater.refresh() }
        .confirmationDialog(confirming == .restore ? "Go back to the previous version?" : "Install the update now?",
                            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            presenting: confirming) { action in
            Button(action == .restore ? "Go Back and Reopen" : "Install and Reopen") {
                updater.replaceApp(action, activity: activity)
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action == .restore
                ? "MediaGrabber will quit and reopen. The version you’re using now is kept, so you can switch again."
                : "MediaGrabber will quit and reopen. Your downloads, history and settings stay as they are, and this version is kept.")
        }
    }

    @ViewBuilder private var controls: some View {
        switch updater.phase {
        case .idle:
            Button("Check for Updates") { updater.check() }
        case .checking:
            working("Checking GitHub…")
        case .available(let version, let bytes):
            Text("Version \(version) is available" + (bytes > 0 ? " (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))." : "."))
            HStack {
                Button("Download Update") { updater.download() }
                if let page = URL(string: "https://github.com/MES30004E/mediagrabber/releases/tag/v\(version)") {
                    Link("What’s New", destination: page)
                }
            }
        case .downloading(let fraction):
            if let fraction {
                ProgressView(value: fraction) { Text("Downloading… \(fraction.formatted(.percent.precision(.fractionLength(0))))") }
                Button("Cancel") { updater.cancel() }
            } else {
                working("Downloading…")
            }
        case .verifying:
            working("Checking the download…")
        case .ready(let version):
            Text("Version \(version) is downloaded and checked.")
            Button("Install and Reopen…") { confirming = .install }.disabled(activity.isBusy)
            if activity.isBusy {
                Text("Finish or discard the active review, download or conversion first.").foregroundColor(.secondary)
            }
        case .preparing:
            working("Getting ready…")
        case .quitting:
            working("Reopening…")
        }
    }

    private func working(_ text: String) -> some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(text)
            if updater.canCancel { Button("Cancel") { updater.cancel() } }
        }
    }

    @ViewBuilder private func goBack(_ previous: String) -> some View {
        Divider()
        Text("Previous version").font(.headline)
        Text("Version \(previous) is kept until the next update, in case you need it.")
            .foregroundColor(.secondary)
        Button("Go Back to \(previous)…") { confirming = .restore }
            .disabled(activity.isBusy || updater.isWorking)
    }
}

/// Explains a failed update once, in the window that opens afterwards.
struct UpdateNotice: ViewModifier {
    @ObservedObject var updater: AppUpdater

    func body(content: Content) -> some View {
        content
            .onAppear { updater.applicationOpened() }
            .alert("MediaGrabber wasn’t updated", isPresented: Binding(
                get: { updater.notice != nil }, set: { if !$0 { updater.notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(updater.notice ?? "") }
    }
}
