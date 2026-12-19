import MorganBackendClient
import SwiftUI

@main
struct MediaGrabberApp: App {
    @StateObject private var library = LibraryStore(file: MediaGrabberApp.libraryFile())
    @State private var journal = MediaGrabberApp.transferJournal()

    private static func transferJournal() -> TransferJournal? {
        #if DEBUG
        if CommandLine.arguments.contains("--native-window-smoke") { return nil }
        #endif
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return TransferJournal(directory: support.appendingPathComponent("MediaGrabber/TransferJournal-v1", isDirectory: true))
    }

    private static func libraryFile() -> LibraryFile? {
        #if DEBUG
        if CommandLine.arguments.contains("--native-window-smoke") { return nil }
        #endif
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return LibraryFile(url: support.appendingPathComponent("MediaGrabber", isDirectory: true)
            .appendingPathComponent("ImportedLibrary-v1.json"))
    }

    var body: some Scene {
        WindowGroup("MediaGrabber") {
            MainWorkspace(service: previewService(), library: library, journal: journal)
                #if DEBUG
                .task { await NativeWindowSmoke.runIfRequested() }
                #endif
        }
    }

    private func previewService() -> PreviewService? {
        #if DEBUG
        if CommandLine.arguments.contains("--native-window-smoke") { return nil }
        #endif
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
           let configuration = BundledWorker.configuration(
               auxiliaryDirectory: Bundle.main.executableURL?.deletingLastPathComponent(),
               state: support.appendingPathComponent("MediaGrabber", isDirectory: true)
           ),
           let workingDirectory = configuration.workingDirectory,
           (try? FileManager.default.createDirectory(at: workingDirectory,
                                                     withIntermediateDirectories: true)) != nil {
            return PreviewService(configuration: configuration)
        }
        #if DEBUG
        return developmentService()
        #else
        return nil
        #endif
    }

    #if DEBUG
    // Explicit source-mode fallback for development only.
    private func developmentService() -> PreviewService? {
        let env = ProcessInfo.processInfo.environment
        guard let python = env["MEDIAGRABBER_DEV_PYTHON"], python.hasPrefix("/"),
              let root = env["MEDIAGRABBER_DEV_ROOT"], root.hasPrefix("/"),
              let state = env["MEDIAGRABBER_DEV_STATE"], state.hasPrefix("/") else { return nil }
        let repository = URL(fileURLWithPath: root, isDirectory: true)
        let stateRoot = URL(fileURLWithPath: state, isDirectory: true)
        var workerEnvironment = ["PYTHONPATH": repository.appendingPathComponent("src").path,
                                 "PYTHONDONTWRITEBYTECODE": "1",
                                 "MORGAN_DATA_DIR": stateRoot.appendingPathComponent("data").path,
                                 "MORGAN_CACHE_DIR": stateRoot.appendingPathComponent("cache").path,
                                 "MORGAN_LOG_DIR": stateRoot.appendingPathComponent("logs").path]
        if let tmp = env["TMPDIR"] { workerEnvironment["TMPDIR"] = tmp }
        return PreviewService(configuration: WorkerConfiguration(
            executable: URL(fileURLWithPath: python),
            workingDirectory: repository, environment: workerEnvironment
        ))
    }
    #endif
}

private struct MainWorkspace: View {
    let service: PreviewService?
    let library: LibraryStore
    let journal: TransferJournal?
    @State private var destination: Destination? = .download

    private enum Destination: Hashable { case download, library, history }

    var body: some View {
        NavigationView {
            List(selection: $destination) {
                Label("Download", systemImage: "arrow.down.circle").tag(Destination.download)
                Label("Library", systemImage: "play.rectangle").tag(Destination.library)
                Label("History", systemImage: "clock").tag(Destination.history)
            }
            .listStyle(.sidebar)
            .frame(minWidth: 150, idealWidth: 165)

            ZStack {
                // Keep the preview's input and selection while browsing Library.
                PreviewWorkspace(service: service)
                    .opacity(destination == .download ? 1 : 0)
                    .allowsHitTesting(destination == .download)
                    .accessibilityHidden(destination != .download)
                if destination == .library {
                    LocalPlaybackWorkspace(library: library)
                }
                if destination == .history {
                    TransferHistoryWorkspace(journal: journal)
                }
            }
            .onChange(of: destination) { if $0 == nil { destination = .download } }
            .frame(minWidth: 540, minHeight: 440)
        }
    }
}

private struct PreviewWorkspace: View {
    let service: PreviewService?
    @State private var input = ""
    @State private var preview = PreviewState()
    @State private var work: Task<Void, Never>?
    @State private var status = "Paste links or search terms to review available media."
    @FocusState private var inputFocused: Bool

    var body: some View {
        Group {
            VStack(alignment: .leading, spacing: 12) {
                Text("Download").font(.title2.bold())
                Text("Links or search terms").font(.headline)
                TextEditor(text: $input)
                    .font(.body)
                    .focused($inputFocused)
                    .accessibilityLabel("Links or search terms")
                    .frame(height: 76)
                    .border(Color.secondary.opacity(0.4))
                    .disabled(work != nil)
                HStack {
                    Button("Analyse", action: analyse)
                        .keyboardShortcut(.defaultAction)
                        .disabled(service == nil || work != nil || PreviewState.inputs(from: input).isEmpty)
                    if work != nil {
                        Button("Cancel") { work?.cancel() }.keyboardShortcut(.cancelAction)
                    }
                }
                Text(service == nil ? "The analysis worker is not configured." : status)
                if preview.stage == .ready && !preview.rows.isEmpty {
                    if preview.requiresMatchReview {
                        Text("Select the matches you want to keep. Match scores are estimates.")
                            .foregroundColor(.secondary)
                    }
                    Table(preview.rows.map(PreviewRow.init), selection: Binding(
                        get: { preview.selected }, set: { preview.select($0) }
                    )) {
                        TableColumn("Title", value: \.item.title)
                        TableColumn("Uploader", value: \.item.uploader)
                        TableColumn("Source", value: \.item.source)
                        TableColumn("Match") { row in
                            Text(row.matchLabel)
                        }
                    }
                    HStack {
                        Button(preview.requiresMatchReview ? "Select Non-Matches" : "Select All") { preview.selectAll() }
                        Button("Select None") { preview.select([]) }
                        Spacer()
                        Text("\(preview.selected.count) selected")
                    }
                } else {
                    Spacer()
                }
            }
            .padding(16)
            .frame(minWidth: 540, minHeight: 440)
        }
        .onAppear { inputFocused = true }
        .onDisappear { work?.cancel() }
    }

    private func analyse() {
        guard let service, work == nil else { return }
        let inputs = PreviewState.inputs(from: input)
        guard !inputs.isEmpty else { return }
        preview = PreviewState()
        status = "Analysing…"
        work = Task { @MainActor in
            defer { work = nil }
            do {
                let result = try await service.analyse(inputs)
                try Task.checkCancellation()
                preview = result
                switch result.stage {
                case .ready: status = result.rows.isEmpty ? "No media found." : "\(result.rows.count) items ready to review."
                case .cancelled: status = "Analysis cancelled."
                default: status = "Analysis failed. Check the input or use the Python fallback for authenticated analysis."
                }
            } catch {
                status = Task.isCancelled ? "Analysis cancelled." : "Analysis couldn't finish. Check the worker setup and try again."
            }
        }
    }
}

private struct PreviewRow: Identifiable {
    let item: MediaItem
    var id: UUID { item.sourceID }
    var matchLabel: String {
        guard PreviewState.isMatchCandidate(item) else { return "—" }
        guard let confidence = item.confidence, confidence.isFinite else { return "Unscored" }
        return (min(100, max(0, confidence)) / 100).formatted(.percent.precision(.fractionLength(0)))
    }
}
