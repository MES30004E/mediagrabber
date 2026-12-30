import AppKit
import MorganBackendClient
import SwiftUI
import UniformTypeIdentifiers

@main
@MainActor
struct MediaGrabberApp: App {
    @StateObject private var library = MediaGrabberApp.makeLibrary()
    @StateObject private var readiness = NativeReadinessCheck()
    @State private var journal = MediaGrabberApp.transferJournal()
    @AppStorage("NativeAppearance-v1") private var savedAppearance = NativeAppearance.system.rawValue
    @AppStorage("NativeDefaultDownloadFolder-v1") private var savedDownloadFolder = Data()

    private static func makeLibrary() -> LibraryStore {
        #if DEBUG
        if let fixture = NativeWindowSmoke.fixtureURL() {
            if let file = NativeWindowSmoke.relinkLibraryFile() {
                return LibraryStore(file: file)
            }
            return LibraryStore(file: nil, previewFixture: fixture)
        }
        #endif
        return LibraryStore(file: libraryFile())
    }

    private static func transferJournal() -> TransferJournal? {
        #if DEBUG
        if CommandLine.arguments.contains("--native-window-smoke") {
            return NativeWindowSmoke.fixtureDirectory().map {
                TransferJournal(directory: $0.appendingPathComponent("SyntheticHistory", isDirectory: true),
                    sharedArchive: SharedArchiveReader(database: $0.appendingPathComponent("downloads.sqlite3")))
            }
        }
        if let root = experimentalState() {
            return TransferJournal(directory: root.appendingPathComponent("TransferJournal-v1", isDirectory: true),
                sharedArchive: SharedArchiveReader(database: sharedArchive(support: root)))
        }
        #endif
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return TransferJournal(directory: support.appendingPathComponent("MediaGrabber/TransferJournal-v1", isDirectory: true),
            sharedArchive: SharedArchiveReader(database: sharedArchive(support: support)))
    }

    private static func sharedArchive(support: URL) -> URL {
        if let root = experimentalState() { return root.appendingPathComponent("data/downloads.sqlite3") }
        let fallbackData = ProcessInfo.processInfo.environment["MORGAN_DATA_DIR"].flatMap { path in
            path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        } ?? support.appendingPathComponent("Morgan Media Downloader", isDirectory: true)
        return fallbackData.appendingPathComponent("downloads.sqlite3")
    }

    private static func experimentalState() -> URL? {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["MEDIAGRABBER_DEV_TRANSFERS"] == "1",
           let state = env["MEDIAGRABBER_DEV_STATE"], state.hasPrefix("/") {
            return URL(fileURLWithPath: state, isDirectory: true)
        }
        #endif
        return nil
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
            let service = previewService()
            MainWorkspace(service: service, library: library, journal: journal, allowsTransfers: allowsTransfers(service), readiness: readiness,
                          savedDownloadFolder: $savedDownloadFolder)
                .onAppear { applyAppearance(NativeAppearance(savedValue: savedAppearance)) }
                .onChange(of: savedAppearance) { value in applyAppearance(NativeAppearance(savedValue: value)) }
        }
        Settings {
            let service = previewService()
            NativeSettings(appearance: Binding(
                get: { NativeAppearance(savedValue: savedAppearance) },
                set: { value in
                    savedAppearance = value.rawValue
                    applyAppearance(value)
                }
            ), savedDownloadFolder: $savedDownloadFolder, readiness: readiness, service: service,
               transfersEnabled: journal != nil && allowsTransfers(service))
            .onAppear { applyAppearance(NativeAppearance(savedValue: savedAppearance)) }
        }
    }

    private func allowsTransfers(_ service: PreviewService?) -> Bool {
        let packaging = Bundle.main.object(forInfoDictionaryKey: "MediaGrabberMediaPackaging") as? String
        let downloadsEnabled = Bundle.main.object(forInfoDictionaryKey: "MediaGrabberReviewedDownloads") as? Bool == true
        return BundledWorker.permitsReviewedDownloads(service?.configuration,
            packaging: packaging, enabled: downloadsEnabled) || Self.experimentalState() != nil
    }

    @MainActor
    private func applyAppearance(_ appearance: NativeAppearance) {
        #if DEBUG
        // The isolated packaged smoke owns its appearance overrides and does
        // not exercise or write preferences from a normal app launch.
        guard NativeWindowSmoke.fixtureDirectory() == nil else { return }
        #endif
        appearance.apply()
    }

    private static var workspaceSmokeEnabled: Bool {
        #if DEBUG
        return NativeWindowSmoke.workspaceDownloadEnabled
        #else
        return false
        #endif
    }

    private func previewService() -> PreviewService? {
        #if DEBUG
        if CommandLine.arguments.contains("--native-window-smoke") {
            guard Self.workspaceSmokeEnabled, let state = NativeWindowSmoke.fixtureDirectory(),
                  let configuration = BundledWorker.configuration(
                    auxiliaryDirectory: Bundle.main.executableURL?.deletingLastPathComponent(), state: state
                  ) else { return nil }
            return PreviewService(configuration: configuration)
        }
        #endif
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
           let configuration = BundledWorker.configuration(
               auxiliaryDirectory: Bundle.main.executableURL?.deletingLastPathComponent(),
               state: Self.experimentalState() ?? support.appendingPathComponent("MediaGrabber", isDirectory: true),
               sharedArchive: Self.sharedArchive(support: support)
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
                                 "MORGAN_LOG_DIR": stateRoot.appendingPathComponent("logs").path,
                                 "MEDIAGRABBER_SHARED_ARCHIVE": stateRoot.appendingPathComponent("data/downloads.sqlite3").path]
        if let tmp = env["TMPDIR"] { workerEnvironment["TMPDIR"] = tmp }
        return PreviewService(configuration: WorkerConfiguration(
            executable: URL(fileURLWithPath: python),
            workingDirectory: repository, environment: workerEnvironment
        ))
    }
    #endif
}

@MainActor
private struct MainWorkspace: View {
    let service: PreviewService?
    let library: LibraryStore
    let journal: TransferJournal?
    let allowsTransfers: Bool
    let readiness: NativeReadinessCheck
    @Binding var savedDownloadFolder: Data
    @State private var destination: Destination? = .download
    @State private var conversionInput: URL?
    @State private var historyReviewInput: FreshReviewInput?
    @State private var previewPlayback: URL?

    private enum Destination: Hashable { case download, library, history, convert }

    private var conversionWorker: WorkerConfiguration? {
        let packaging = Bundle.main.object(forInfoDictionaryKey: "MediaGrabberMediaPackaging") as? String
        #if DEBUG
        if let state = NativeWindowSmoke.fixtureDirectory() {
            let worker = BundledWorker.configuration(
                auxiliaryDirectory: Bundle.main.executableURL?.deletingLastPathComponent(), state: state)
            return BundledWorker.conversionConfiguration(worker, packaging: packaging)
        }
        #endif
        return BundledWorker.conversionConfiguration(service?.configuration, packaging: packaging)
    }

    var body: some View {
        let conversionWorker = self.conversionWorker
        NavigationView {
            List(selection: $destination) {
                Label("Download", systemImage: "arrow.down.circle").tag(Destination.download)
                Label("Library", systemImage: "play.rectangle").tag(Destination.library)
                Label("History", systemImage: "clock").tag(Destination.history)
                if conversionWorker != nil {
                    Label("Convert", systemImage: "arrow.triangle.2.circlepath").tag(Destination.convert)
                }
            }
            .listStyle(.sidebar)
            .frame(minWidth: 150, idealWidth: 165)

            ZStack {
                // Keep the preview's input and selection while browsing Library.
                PreviewWorkspace(service: service, journal: allowsTransfers ? journal : nil, historyReviewInput: $historyReviewInput,
                                 isVisible: destination == .download, readiness: readiness, savedDownloadFolder: $savedDownloadFolder)
                    .opacity(destination == .download ? 1 : 0)
                    .allowsHitTesting(destination == .download)
                    .accessibilityHidden(destination != .download)
                if destination == .library {
                    LocalPlaybackWorkspace(library: library,
                        prepareConversion: conversionWorker != nil
                            ? { input in
                                conversionInput = input
                                destination = .convert
                            }
                            : nil, previewPlayback: previewPlayback)
                }
                if destination == .history {
                    TransferHistoryWorkspace(journal: journal, library: library, reviewAgain: service != nil ? { suggestion in
                        historyReviewInput = suggestion
                        destination = .download
                    } : nil)
                }
                if let conversionWorker {
                    ConversionWorkspace(worker: conversionWorker, library: library, requestedSource: $conversionInput,
                                        isVisible: destination == .convert)
                        .opacity(destination == .convert ? 1 : 0)
                        .allowsHitTesting(destination == .convert)
                        .accessibilityHidden(destination != .convert)
                }
            }
            .onChange(of: destination) { if $0 == nil { destination = .download } }
            .frame(minWidth: 540, minHeight: 440)
        }
        #if DEBUG
        .task {
            await NativeWindowSmoke.runIfRequested(journal: journal, library: library,
                                                   conversionWorker: conversionWorker) { screen, playback in
                previewPlayback = playback
                switch screen {
                case .download: destination = .download
                case .library: destination = .library
                case .history: destination = .history
                case .convert: destination = .convert
                }
            }
        }
        #endif
    }
}

@MainActor
private struct PreviewWorkspace: View {
    let service: PreviewService?
    let journal: TransferJournal?
    @Binding var historyReviewInput: FreshReviewInput?
    let isVisible: Bool
    @ObservedObject var readiness: NativeReadinessCheck
    @Binding var savedDownloadFolder: Data
    @State private var confirmingHistoryInput = false
    @State private var confirmingStagedInput = false
    @State private var stagedExternalInput: String?
    @State private var dropTargeted = false
    @State private var pendingDrop: UUID?
    @State private var dropLoad: Foundation.Progress?
    @State private var input = ""
    @State private var parsedInputs: [String] = []
    @State private var inputIssue: PreviewState.InputIssue? = .empty
    @State private var inputGroups: [[String]] = []
    @State private var selectedInputGroup = 0
    @State private var pendingGroupInput: String?
    @State private var canSplitFailedGroup = false
    @State private var preview = PreviewState()
    @State private var previewQuery = ""
    @State private var previewPage = 0
    @State private var filteredPreview: (FilterKey, PreviewState.SearchResult)?
    @State private var work: Task<Void, Never>?
    @State private var analysisCount: Int?
    @State private var status = "Paste links or search terms to review available media."
    @State private var review: AsyncStream<TransferIntent>.Continuation?
    @State private var pickingFolder = false
    @State private var forcedFolderReview: ReviewedTransfer.ConfirmedBatch?
    @State private var checkingDownloadFolder = false
    @State private var confirming = false
    @State private var proposed: TransferIntent?
    @State private var forceCandidate: TransferIntent?
    @State private var transferring = false
    @State private var transferProgress: TransferProgressSnapshot?
    @State private var batchProgress: ReviewedTransfer.BatchProgress?
    @State private var batchRun: BatchRun?
    @State private var batchPause: BatchPause?
    @State private var pauseRequested = false
    @State private var batchPaused = false
    @State private var stopControl: TransferStop?
    @State private var stopPending = false
    @State private var discardingReview = false
    @State private var runningBatch = false
    @State private var batchReview: ReviewedTransfer.ConfirmedBatch?
    @State private var batchArchiveLabels: [UUID: String] = [:]
    @State private var batchReviewStatus: String?
    @State private var batchReviewTask: Task<Void, Never>?
    @State private var preferences = TransferPreferences()
    @AppStorage("NativeDownloadPreferences-v1") private var savedPreferences = Data()
    @State private var loadedPreferences = false
    @State private var connection = NativeConnection()
    @State private var authentication = NativeAuthentication()
    @State private var showingAuthentication = false
    @State private var mediaToolNotice: String?
    @State private var reviewedMediaTools: [String: Bool]?
    @State private var choosingCookieExport = false
    @State private var preferencesBySource: [UUID: TransferPreferences] = [:]
    // From an earlier batch's unfinished items, until other input replaces them.
    @State private var savedChoices: [String: TransferPreferences] = [:]
    @State private var restoredSources: Set<UUID> = []
    @State private var editingOverride = false
    @State private var overrideEdit: TransferPreferences.OverrideEdit?
    @State private var overrideDraft = TransferPreferences()
    @State private var inspectReviewed: ((UUID) async throws -> InspectedMedia)?
    @State private var inspectionWork: Task<Void, Never>?
    @State private var inspection: InspectedMedia?
    @State private var inspectionNotice: String?
    @FocusState private var inputFocused: Bool
    #if DEBUG
    @State private var smokeDownloadResult: DownloadCompleted?
    @State private var smokeFolderControlMounted = false
    #endif

    private struct TransferIntent: Sendable {
        let source: UUID
        let name: String
        let parent: URL
        let confirmedParent: TransferDestination.ConfirmedParent
        var force = false
        var batch: ReviewedTransfer.ConfirmedBatch? = nil
        var preferences = TransferPreferences()
        var overrides: [UUID: TransferPreferences] = [:]
        var hiddenSelectionCount = 0
        var selection: Set<UUID> { batch.map { Set($0.sources) } ?? [source] }
    }

    private struct FilterKey: Equatable {
        let request: UUID
        let term: String
    }

    private enum DownloadFolderRequest {
        case picked(Result<URL, Error>), saved(Data)
    }

    private var defaultFolderChoice: Data? {
        #if DEBUG
        if NativeWindowSmoke.fixtureDirectory() != nil { return nil }
        #endif
        return TransferDestination.DefaultFolder.restore(savedDownloadFolder) == nil ? nil : savedDownloadFolder
    }

    private var filterKey: FilterKey? {
        let term = previewQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, let request = preview.completedRequestID else { return nil }
        return FilterKey(request: request, term: term)
    }

    private var visiblePreview: PreviewState.SearchResult? {
        guard let filteredPreview, filteredPreview.0 == filterKey else { return nil }
        return filteredPreview.1
    }

    private func canActOnVisibleSelection(_ selection: Set<UUID>) -> Bool {
        guard filterKey != nil else { return true }
        guard let visiblePreview else { return false }
        return !selection.isDisjoint(with: visiblePreview.ids)
    }

    private var currentOverrideEdit: TransferPreferences.OverrideEdit? {
        guard isVisible, review != nil, !transferring, !pickingFolder, !checkingDownloadFolder, !confirming else { return nil }
        let rows: [PreviewRow]
        if filterKey != nil {
            guard let visiblePreview else { return nil }
            rows = visiblePreview.rows
        } else {
            rows = preview.tableRows
        }
        let page = min(previewPage, max(0, PreviewRow.pageCount(for: rows.count) - 1))
        return .init(request: preview.completedRequestID, selected: preview.selected,
                     visible: Set(PreviewRow.page(page, of: rows).map(\.id)))
    }

    private func finishOverrideEdit(using value: TransferPreferences?) {
        if let updated = overrideEdit?.updated(preferencesBySource, using: value, current: currentOverrideEdit) {
            preferencesBySource = updated
            if let targets = overrideEdit?.targets { restoredSources.subtract(targets) }
        } else {
            status = "The review or selection changed. No item options were updated."
        }
        editingOverride = false
    }

    @ViewBuilder private var overrideControls: some View {
        if let edit = currentOverrideEdit {
            let singleSelection = edit.targets.count == 1 && preview.selected.count == 1
            Button(singleSelection ? "Options for Selected Item…" : "Options for Selected Items on This Page…") {
                guard currentOverrideEdit == edit else { return }
                overrideEdit = edit
                if edit.targets.count == 1, let id = edit.targets.first {
                    overrideDraft = preferencesBySource[id] ?? preferences
                } else {
                    overrideDraft = preferences
                }
                editingOverride = true
            }
            if edit.targets.count == 1, let id = edit.targets.first, let specific = preferencesBySource[id] {
                Text("Item override: \(specific.summary)").foregroundColor(.secondary)
            } else if edit.targets.count > 1 {
                let count = edit.targets.filter { preferencesBySource[$0] != nil }.count
                Text("\(count) of \(edit.targets.count) selected here use overrides.").foregroundColor(.secondary)
            }
        }
    }

    private var overrideEditor: some View {
        let count = overrideEdit?.targets.count ?? 0
        let stale = overrideEdit == nil || currentOverrideEdit != overrideEdit
        let source = overrideEdit?.targets.first
        let item = !stale && count == 1 ? source.flatMap { preview.item(withID: $0) } : nil
        return VStack(alignment: .leading, spacing: 14) {
            Text(count == 1 ? "Options for Selected Item" : "Options for \(count) Selected Items on This Page").font(.headline)
            if let item {
                Text(item.title).lineLimit(2)
            }
            Text("Applying replaces overrides for the selected rows on this page. Other rows and the batch defaults stay unchanged.")
                .foregroundColor(.secondary)
            if stale {
                Text("The review or selection changed. Close this editor and select the rows again.")
                    .foregroundColor(.secondary)
            }
            let updated = inspection.flatMap { $0.sourceID == item?.sourceID ? $0 : nil }
            TransferPreferenceControls(preferences: $overrideDraft,
                reviewedDetails: updated.map(ReviewedMediaDetails.init) ?? item.map(ReviewedMediaDetails.init))
            if let item, inspectReviewed != nil {
                HStack {
                    Button("Check Formats and Languages") { startInspection(for: item.sourceID) }
                        .disabled(inspectionWork != nil)
                    if inspectionWork != nil { ProgressView().controlSize(.small) }
                }
                if let updated {
                    inspectionSummary(updated)
                    if updated.requiredAudioLanguage == true { audioLanguageControl(updated) }
                    if updated.exactStreamSelection == true { exactStreamControls(updated) }
                }
                if let inspectionNotice { Text(inspectionNotice).foregroundColor(.secondary) }
            }
            if let requiredAudio = overrideDraft.audioLanguage {
                HStack {
                    Text("Required audio: \(requiredAudio)")
                    Button("Use Automatic Audio") { overrideDraft.audioLanguage = nil }
                }
            }
            if let selectedVideo = overrideDraft.videoFormatID {
                HStack {
                    Text("Selected video stream: \(selectedVideo)")
                    Button("Use Automatic Video") { overrideDraft.videoFormatID = nil }
                }
            }
            if let selectedAudio = overrideDraft.audioFormatID {
                HStack {
                    Text("Selected audio stream: \(selectedAudio)")
                    Button("Use Automatic Audio") { overrideDraft.audioFormatID = nil }
                }
            }
            HStack {
                Button("Use Batch Defaults") { finishOverrideEdit(using: nil) }
                    .disabled(stale)
                Spacer()
                Button("Cancel") { editingOverride = false }.keyboardShortcut(.cancelAction)
                Button(count == 1 ? "Apply to Item" : "Apply to \(count) Items") { finishOverrideEdit(using: overrideDraft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!overrideDraft.areValid || stale)
            }
        }
        .padding(20)
        .frame(minWidth: 530)
        .onChange(of: overrideDraft.output) { _ in
            if overrideDraft.isAudio && overrideDraft.videoFormatID != nil {
                overrideDraft.videoFormatID = nil
                inspectionNotice = "The video stream choice was cleared for audio-only output."
            }
        }
    }

    private func inspectionSummary(_ item: InspectedMedia) -> some View {
        let heights = Set(item.formats.compactMap { $0.video ? $0.height : nil }).sorted(by: >)
        let languages = Set(item.formats.compactMap { $0.audio && !$0.language.isEmpty ? $0.language : nil }).sorted()
        return VStack(alignment: .leading, spacing: 4) {
            Text("\(item.formats.count) format entries reported\(item.formatsTruncated ? " (limited)" : "").")
            if !heights.isEmpty { Text("Video heights: \(heights.prefix(12).map { "\($0)p" }.joined(separator: ", "))") }
            if !languages.isEmpty { Text("Audio languages: \(languages.prefix(12).joined(separator: ", "))") }
            Text("This is a format summary. Download options still apply at transfer time.")
        }
        .foregroundColor(.secondary)
    }

    @ViewBuilder private func audioLanguageControl(_ item: InspectedMedia) -> some View {
        let languages = Set(item.formats.filter { $0.audio && TransferPreferences.isAudioLanguage($0.language) }
            .map(\.language)).sorted()
        if !languages.isEmpty && overrideDraft.audioFormatID == nil && overrideDraft.videoFormatID == nil {
            Menu("Require Audio Language") {
                ForEach(Array(languages.prefix(20)), id: \.self) { code in
                    Button(code) { overrideDraft.audioLanguage = code }
                }
            }
            Text(languages.count > 20 ? "Showing the first 20 reported audio languages. A required language won’t be substituted." :
                "A required language won’t be substituted if it’s unavailable at download time.")
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder private func exactStreamControls(_ item: InspectedMedia) -> some View {
        let choices = InspectedStreamChoices(item, preferences: overrideDraft)
        HStack {
            if !choices.video.isEmpty {
                Menu("Choose Video Stream") {
                    ForEach(choices.video.prefix(20), id: \.id) { stream in
                        Button(streamLabel(stream)) { overrideDraft.videoFormatID = stream.id }
                    }
                }
            }
            if !choices.audio.isEmpty && overrideDraft.audioLanguage == nil {
                Menu("Choose Audio Stream") {
                    ForEach(choices.audio.prefix(20), id: \.id) { stream in
                        Button(streamLabel(stream)) { overrideDraft.audioFormatID = stream.id }
                    }
                }
            }
        }
        if choices.video.count > 20 || choices.audio.count > 20 {
            Text("Stream menus show up to 20 compatible choices each.").foregroundColor(.secondary)
        }
    }

    private func streamLabel(_ stream: InspectedMedia.Format) -> String {
        var parts = [stream.id]
        if let height = stream.height { parts.append("\(height)p") }
        if !stream.container.isEmpty { parts.append(stream.container) }
        if !stream.language.isEmpty { parts.append(stream.language) }
        if stream.video && stream.audio { parts.append("includes audio") }
        return parts.joined(separator: " · ")
    }

    @MainActor private func startInspection(for source: UUID) {
        guard inspectionWork == nil, let inspectReviewed, let edit = overrideEdit,
              edit.targets == [source], currentOverrideEdit == edit else { return }
        inspection = nil
        inspectionNotice = nil
        inspectionWork = Task { @MainActor in
            defer { if !Task.isCancelled { inspectionWork = nil } }
            do {
                let result = try await inspectReviewed(source)
                guard !Task.isCancelled, editingOverride, currentOverrideEdit == edit else { return }
                inspection = result
            } catch {
                guard !Task.isCancelled, editingOverride, currentOverrideEdit == edit else { return }
                inspectionNotice = "Media details couldn’t be checked with this review’s connection and sign-in. Existing choices were kept."
            }
        }
    }

    private func clearInspection() {
        inspectionWork?.cancel()
        inspectionWork = nil
        inspection = nil
        inspectionNotice = nil
    }

    var body: some View {
        let key = filterKey
        let isFiltered = key != nil
        let currentResults = visiblePreview
        let results = isFiltered ? currentResults?.rows ?? [] : preview.tableRows
        let pageCount = PreviewRow.pageCount(for: results.count)
        let displayedPage = min(previewPage, max(0, pageCount - 1))
        let pageRows = PreviewRow.page(displayedPage, of: results)
        let pageIDs = Set(pageRows.map(\.id))
        let requestID = preview.completedRequestID
        let hiddenSelected = currentResults.map { preview.hiddenSelectionCount(visible: $0.ids) } ?? 0
        VStack(spacing: 0) {
            ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                Text("Download").font(.title2.bold())
                    .id("download-heading")
                if let suggestion = historyReviewInput {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(suggestion.links.count == 1 ? "Review a previous download" : "Review previous downloads").font(.headline)
                        if suggestion.links.count == 1, let link = suggestion.links.first {
                            Text(link).lineLimit(1).truncationMode(.middle)
                        } else {
                            Text("\(suggestion.links.count) links from recorded attempts.").foregroundColor(.secondary)
                        }
                        Text("Start a fresh analysis. For restricted media, you may need the original link and an authorized session.")
                            .font(.callout).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button(suggestion.links.count == 1 ? "Use History Link" : "Use History Links") {
                                switch historyInputAction {
                                case .use: useHistoryInput(suggestion)
                                case .confirmReplacement: confirmingHistoryInput = true
                                case .unavailable: break
                                }
                            }
                            .disabled(!canUseHistoryInput)
                            Button("Dismiss") { historyReviewInput = nil }
                        }
                        if !canUseHistoryInput {
                            Text("Finish or discard the current work before using this link.")
                                .font(.callout).foregroundColor(.secondary)
                        }
                    }
                }
                downloadInputControls
                if !transferring {
                    DisclosureGroup("Download Readiness") {
                        ReadinessControls(readiness: readiness, service: service, transfersEnabled: journal != nil)
                    }
                }
                if !inputGroups.isEmpty {
                    HStack {
                        Text("Input group \(selectedInputGroup + 1) of \(inputGroups.count)")
                            .foregroundColor(.secondary)
                        Button("Previous Group") { loadInputGroup(selectedInputGroup - 1) }
                            .disabled(work != nil || selectedInputGroup == 0)
                        Button("Next Group") { loadInputGroup(selectedInputGroup + 1) }
                            .disabled(work != nil || selectedInputGroup + 1 >= inputGroups.count)
                    }
                }
                DisclosureGroup("Connection Options") {
                    Picker("Connection", selection: $connection.mode) {
                        ForEach(NativeConnection.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    if connection.usesEndpoint {
                        HStack {
                            TextField("Proxy host", text: $connection.host).accessibilityLabel("Proxy host")
                            TextField("Port", text: $connection.port).accessibilityLabel("Proxy port").frame(width: 75)
                        }
                        if connection.configuration == nil {
                            Text("Enter a host and port only, without a URL or credentials.").foregroundColor(.secondary)
                        }
                    }
                    if connection.mode == .externalTor {
                        TextField("Local Tor SOCKS port", text: $connection.torPort)
                            .accessibilityLabel("Local Tor SOCKS port")
                        if connection.configuration == nil {
                            Text("Enter a local SOCKS port from 1 to 65535.").foregroundColor(.secondary)
                        }
                    }
                    Text(connection.explanation).foregroundColor(.secondary)
                }
                .disabled(work != nil)
                DisclosureGroup("Authentication", isExpanded: $showingAuthentication) {
                    Toggle("Use a signed-in browser for this review", isOn: Binding(
                        get: { authentication.allowBrowserSession },
                        set: { enabled in
                            if enabled { authentication.clearChoice() }
                            authentication.allowBrowserSession = enabled
                        }))
                    if authentication.allowBrowserSession {
                        Picker("Browser", selection: $authentication.browser) {
                            ForEach(NativeAuthentication.Browser.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        Text("Only use a browser session you’re authorized to access. macOS may ask for permission. This choice isn’t saved.")
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Button("Choose Cookie Export…") { choosingCookieExport = true }
                        if authentication.importedFile != nil {
                            Text("File selected for one review").foregroundColor(.secondary)
                            Button("Clear") { authentication.importedFile = nil }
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
                        Text("For this review only. Use HTTPS YouTube links or Watch Later. This uses an existing secure session; it does not set up Companion or sign you in.")
                            .foregroundColor(.secondary)
                    }
                    if let setup = CompanionSetupControls.bundled() { setup }
                    if connection.usesProxy && authentication.usesAuthentication {
                        Text("Signing in can identify you to the site even when you use a proxy.")
                            .foregroundColor(.secondary)
                    }
                }
                .fileImporter(isPresented: $choosingCookieExport, allowedContentTypes: [.plainText]) { result in
                    guard work == nil, case .success(let file) = result else { return }
                    authentication.clearChoice()
                    authentication.importedFile = file
                }
                .disabled(work != nil)
                Text(service == nil ? "The analysis worker is not configured." : status)
                if let analysisCount {
                    ProgressView(analysisCount == 0 ? "Looking for media…" : "\(analysisCount) items found so far…")
                }
                if service != nil, journal == nil {
                    Text("Analysis only — downloads are disabled in this build.")
                        .font(.callout).foregroundColor(.secondary)
                }
                if let mediaToolNotice { Text(mediaToolNotice).foregroundColor(.secondary) }
                if service != nil, work == nil, let inputIssue, inputIssue != .empty {
                    Text(inputIssue.message).foregroundColor(.secondary)
                }
                if transferring {
                    if runningBatch && !stopPending, let batchPause,
                       pauseRequested || (batchProgress?.remaining ?? 0) > 0 {
                        if batchPaused {
                            Label("Batch paused. Waiting items will not start.", systemImage: "pause.circle")
                                .foregroundColor(.secondary)
                        } else if pauseRequested {
                            Text("The current item will finish before the batch pauses.").foregroundColor(.secondary)
                        }
                        Button(batchPaused ? "Resume Batch" : (pauseRequested ? "Keep Batch Running" : "Pause After Current Item")) {
                            if pauseRequested {
                                batchPause.resume()
                                pauseRequested = false
                                if batchPaused { status = "Checking the next item…" }
                                batchPaused = false
                            } else {
                                batchPause.pause()
                                pauseRequested = true
                            }
                        }
                    }
                    if let batchProgress {
                        Text(batchProgress.label)
                            .foregroundColor(.secondary)
                            .accessibilityIdentifier("batch-progress-summary")
                    }
                    if let update = transferProgress {
                        if let fraction = update.fraction {
                            ProgressView(value: fraction) {
                                Text(update.stage)
                            } currentValueLabel: {
                                Text((update.estimated ? "Estimated " : "") +
                                     fraction.formatted(.percent.precision(.fractionLength(0))))
                            }
                        } else {
                            ProgressView(update.stage)
                        }
                        Text(transferRateLabel(update)).foregroundColor(.secondary)
                    } else if !batchPaused {
                        ProgressView(stopControl == nil ? "Checking download history…" : "Preparing transfer…")
                    }
                }
                if let batchRun {
                    BatchRunPanel(run: batchRun, pause: batchPause) { review in
                        guard canUseHistoryInput, self.batchRun?.id == batchRun.id, !review.links.isEmpty else { return }
                        let guidance = review.links.count > PreviewState.maximumInputs
                            ? "Choose Split Input for Review before analysing."
                            : "Choose Authentication if needed, then Analyse."
                        stageReviewInput(review.links.joined(separator: "\n"),
                            message: "Batch links ready. \(guidance)", choices: review.choices)
                    }
                    .id(batchRun.id)
                }
                if batchRun == nil && preview.stage == .ready && !preview.tableRows.isEmpty {
                    if let access = preview.reviewAccess {
                        Text(access.message)
                            .font(.callout).foregroundColor(.secondary)
                            .accessibilityIdentifier("review-authentication-mode")
                    }
                    if preview.requiresMatchReview {
                        Text("Select the matches you want to keep. Match scores are estimates.")
                            .foregroundColor(.secondary)
                    }
                    if !restoredSources.isEmpty {
                        HStack {
                            Text("Choices restored from the earlier batch: \(restoredSources.count) items.")
                                .foregroundColor(.secondary)
                            Button("Use Batch Defaults Instead") {
                                for id in restoredSources { preferencesBySource.removeValue(forKey: id) }
                                restoredSources = []
                                savedChoices = [:]
                            }
                            .disabled(transferring || confirming)
                        }
                        .accessibilityIdentifier("restored-item-choices")
                    }
                    TextField("Search results", text: $previewQuery)
                        .accessibilityLabel("Search analysis results")
                        .disabled(transferring)
                    if isFiltered && currentResults == nil {
                        ProgressView("Searching analysis results…")
                            .frame(minHeight: 210)
                    } else if results.isEmpty {
                        Text("No results match this search.").foregroundColor(.secondary)
                        Spacer()
                    } else {
                        if pageCount > 1 {
                            HStack {
                                Button("Previous Page") { previewPage = displayedPage - 1 }.disabled(displayedPage == 0)
                                Text("Page \(displayedPage + 1) of \(pageCount) · \(results.count) results")
                                    .foregroundColor(.secondary)
                                Button("Next Page") { previewPage = displayedPage + 1 }.disabled(displayedPage + 1 >= pageCount)
                            }
                            .disabled(transferring)
                        }
                        Table(pageRows, selection: Binding(
                            get: { preview.selected.intersection(pageIDs) },
                            set: {
                                guard key == filterKey, requestID == preview.completedRequestID,
                                      displayedPage == previewPage else { return }
                                selectDownloadRows($0, onPage: pageIDs)
                            }
                        )) {
                            TableColumn("Title", value: \.item.title)
                            TableColumn("Uploader", value: \.item.uploader)
                            TableColumn("Source / Archive") { row in
                                let label = batchArchiveLabels[row.id] ?? row.item.source
                                Text(label).help(label)
                            }
                            TableColumn("Match") { row in
                                Text(row.matchLabel)
                            }
                        }
                        .frame(minHeight: 210, idealHeight: 280, maxHeight: 340)
                        .disabled(transferring)
                        #if DEBUG
                        .task(id: requestID) { @MainActor in
                            // A completed review can replace the rows in an
                            // already-mounted Table without another onAppear.
                            guard !Task.isCancelled, preview.completedRequestID == requestID else { return }
                            NativeWindowSmoke.recordDownloadPage(visibleCount: pageRows.count, totalCount: results.count)
                        }
                        #endif
                    }
                    HStack {
                        Button(preview.requiresMatchReview ? "Select All Non-Matches" : "Select All Results") {
                            preview.selectAll(); forceCandidate = nil; clearBatchReview()
                        }
                        Button("Select None") { preview.select([]); forceCandidate = nil; clearBatchReview() }
                        if pageCount > 1 {
                            Menu("This Page") {
                                Button(preview.requiresMatchReview ? "Select Non-Matches on This Page" : "Select This Page") {
                                    guard requestID == preview.completedRequestID, key == filterKey, displayedPage == previewPage else { return }
                                    preview.addDefaultSelection(on: pageIDs)
                                    forceCandidate = nil
                                    clearBatchReview()
                                }
                                Button("Clear Selection on This Page") {
                                    guard requestID == preview.completedRequestID, key == filterKey, displayedPage == previewPage else { return }
                                    preview.selectVisible([], visible: pageIDs)
                                    forceCandidate = nil
                                    clearBatchReview()
                                }
                            }
                            .fixedSize()
                        }
                        Spacer()
                        if currentResults != nil {
                            Text("\(results.count) shown · \(preview.selected.count) selected total")
                        } else {
                            Text("\(preview.selected.count) selected")
                        }
                    }
                    .disabled(transferring)
                    if hiddenSelected > 0 {
                        HStack {
                            Text("\(hiddenSelected) selected outside this search.").foregroundColor(.secondary)
                            Button("Keep Only Search Matches") {
                                guard key == filterKey, let current = visiblePreview else { return }
                                preview.keepOnlyVisibleSelection(current.ids)
                                forceCandidate = nil
                                clearBatchReview()
                            }
                            Button("Clear Search") { previewQuery = "" }
                        }
                        .disabled(transferring)
                    }
                    if review != nil {
                        DisclosureGroup("Download Options") {
                            TransferPreferenceControls(preferences: $preferences)
                            VStack(alignment: .leading, spacing: 6) {
                                Button("Reset Download Options") { preferences = .init() }
                                overrideControls
                            }
                        }
                        .disabled(transferring)
                        if preview.selected.count > 1 {
                            Button(batchReview == nil ? "Check Selected Downloads" : "Check Selected Downloads Again") {
                                checkSelectedDownloads()
                            }
                                .disabled(transferring || batchReviewTask != nil || !canActOnVisibleSelection(preview.selected))
                            if let batchReviewStatus { Text(batchReviewStatus).foregroundColor(.secondary) }
                            if let batchReview {
                                Text(batchReview.review.actionSummary).font(.headline)
                                Text(batchReview.review.summary).foregroundColor(.secondary)
                                ForEach(batchReview.review.guidance, id: \.self) { message in
                                    Text(message).font(.callout).foregroundColor(.secondary)
                                }
                                if batchReview.review.deferred > 0 {
                                    Button("Check More Items") {
                                        checkSelectedDownloads(continueReview: true)
                                    }
                                    .disabled(transferring || batchReviewTask != nil || !canActOnVisibleSelection(preview.selected))
                                }
                                if batchReview.review.existing > 0 {
                                    let forceNeedsTools = needsMediaTools(forceVerified: true)
                                    Button("Force Re-download Verified Copies…") {
                                        chooseDownloadFolder(forceVerified: true)
                                    }
                                    .disabled(transferring || checkingDownloadFolder || batchReviewTask != nil ||
                                              !preferences.subtitlesAreValid || forceNeedsTools ||
                                              !canActOnVisibleSelection(preview.selected))
                                    if forceNeedsTools && !selectionNeedsMediaTools {
                                        Text("Re-downloading these copies with the selected options requires FFmpeg and FFprobe.")
                                            .font(.callout).foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                        if selectionNeedsMediaTools && (preview.selected.count == 1 || batchReview != nil) {
                            Text("Some selected options need FFmpeg and FFprobe. Choose Automatic without embedded subtitles, or use a build with both tools.")
                                .foregroundColor(.secondary)
                        }
                        if let candidate = forceCandidate, preview.selected == [candidate.source],
                           !isFiltered || currentResults?.ids.contains(candidate.source) == true {
                            Button("Force Re-download…") {
                                var intent = candidate
                                intent.force = true
                                intent.preferences = preferencesBySource[candidate.source] ?? preferences
                                proposed = intent
                                confirming = true
                            }
                            .disabled(transferring || checkingDownloadFolder || !preferences.subtitlesAreValid || selectionNeedsMediaTools)
                        }
                    }
                }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            #if DEBUG
            .onChange(of: batchRun?.id) { id in
                guard NativeWindowSmoke.workspaceDownloadEnabled else { return }
                if let id { scroll.scrollTo(id, anchor: .top) }
                else { scroll.scrollTo("download-heading", anchor: .top) }
            }
            #endif
            }
            Divider()
            HStack {
                Button("Analyse", action: analyse)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isVisible || service == nil || work != nil || readiness.isChecking ||
                              inputIssue != nil || connection.configuration == nil)
                if work != nil {
                    Button(cancelLabel, action: stopWork)
                        .disabled(!isVisible || stopPending)
                        .keyboardShortcut(.cancelAction)
                }
                if checkingDownloadFolder { ProgressView("Checking folder…") }
                if work == nil, canOfferInputGrouping {
                    Button("Split Input for Review") {
                        guard let groups = PreviewState.inputGroups(from: input) else {
                            status = "This input can’t be split safely. Check for an overlong line or hidden control characters."
                            return
                        }
                        inputGroups = groups
                        loadInputGroup(0)
                    }
                }
                if work == nil, canSplitFailedGroup {
                    Button("Split Into Smaller Groups") { splitFailedGroup() }
                }
                Spacer()
                if review != nil, preview.stage == .ready {
                    Group {
                        if let saved = defaultFolderChoice {
                            Menu("Download To…") {
                                Button("Use Default Folder…") { chooseDownloadFolder(saved: saved) }
                                Button("Choose Another Folder…") { chooseDownloadFolder() }
                            }
                        } else {
                            Button("Choose Download Folder…") { chooseDownloadFolder() }
                        }
                    }
                        .disabled(preview.selected.isEmpty || transferring || checkingDownloadFolder || batchReviewTask != nil || !preferences.subtitlesAreValid ||
                                  (selectionNeedsMediaTools && (preview.selected.count == 1 || batchReview != nil)) ||
                                  !canActOnVisibleSelection(preview.selected))
                        #if DEBUG
                        .onAppear {
                            if NativeWindowSmoke.workspaceDownloadEnabled { smokeFolderControlMounted = true }
                        }
                        #endif
                }
            }
            .padding(16)
        }
        .frame(minWidth: 540, minHeight: 440)
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            let forcedReview = forcedFolderReview
            forcedFolderReview = nil
            Task { @MainActor in await receiveDownloadFolder(.picked(result), forcedReview: forcedReview) }
        }
        .confirmationDialog("Start reviewed downloads?", isPresented: $confirming, titleVisibility: .visible,
                            presenting: proposed) { intent in
            Button(intent.force ? (intent.batch == nil ? "Force Re-download" : "Download Including Verified Copies") :
                    (intent.batch == nil ? "Download One Item" : "Download Eligible Items")) {
                confirmDownload(intent)
            }
            Button("Cancel", role: .cancel) { proposed = nil }
        } message: { intent in
            if let batch = intent.batch {
                let scope = intent.hiddenSelectionCount > 0 ? "\nIncludes \(intent.hiddenSelectionCount) selections outside the current search." : ""
                let unknown = batch.review.unknownIdentity > 0 ? "\n\(batch.review.unknownIdentity) ready items couldn’t be checked for duplicates." : ""
                let deferred = batch.review.deferred > 0 ? "\n\(batch.review.deferred) items still awaiting a file check will not start." : ""
                let force = intent.force ? "\nIncludes \(batch.review.existing) verified copies for re-download. Existing files will not be replaced." : ""
                Text("\(batch.review.actionSummary(forceVerified: intent.force))\n\(batch.review.summary)\(scope)\(unknown)\(deferred)\(force)\nDefault: \(intent.preferences.summary). Item overrides: \(intent.overrides.count). Eligible items will use separate new folders inside \(intent.parent.path). Files are rechecked before each transfer.")
            } else {
                Text("\(intent.name) will be saved in a new attempt folder inside \(intent.parent.path). Format: \(intent.preferences.summary).")
            }
        }
        .alert("Replace the current Download input?", isPresented: $confirmingHistoryInput, presenting: historyReviewInput) { suggestion in
            Button("Replace Input") { useHistoryInput(suggestion) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This replaces the current links, search terms, and any staged input groups. Nothing will run until you choose Analyse.")
        }
        .onAppear {
            inputFocused = isVisible
            #if DEBUG
            if NativeWindowSmoke.fixtureDirectory() != nil {
                if !NativeWindowSmoke.workspaceDownloadEnabled { showSmokeReview() }
                return
            }
            #endif
            if !loadedPreferences {
                preferences = TransferPreferences.restore(savedPreferences)
                loadedPreferences = true
            }
        }
        #if DEBUG
        .task { await runDownloadWorkspaceSmoke() }
        #endif
        .onChange(of: preferences) { value in
            #if DEBUG
            if NativeWindowSmoke.fixtureDirectory() != nil { return }
            #endif
            guard loadedPreferences, journal != nil, let data = value.savedData(), data != savedPreferences else { return }
            savedPreferences = data
        }
        .onChange(of: input) { value in
            clearPendingDrop()
            dismissStagedInput()
            updateInputs(value)
        }
        .onChange(of: previewQuery) { _ in previewPage = 0 }
        .onChange(of: isVisible) { visible in
            // The workspace stays mounted to retain review and transfers.
            // Its hidden editor must not keep receiving keyboard input.
            inputFocused = visible && work == nil
            if !visible {
                clearPendingDrop()
                dismissStagedInput()
                editingOverride = false
            }
        }
        .task(id: pendingDrop) { @MainActor in
            guard let ticket = pendingDrop else { return }
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            guard !Task.isCancelled, pendingDrop == ticket else { return }
            clearPendingDrop()
            status = "The browser link couldn’t be read. Copy and paste it instead."
        }
        .task(id: key) { @MainActor in
            guard !Task.isCancelled, key == filterKey else { return }
            guard let key else { filteredPreview = nil; return }
            let rows = preview.tableRows
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
                let result = try await PreviewState.search(rows, query: key.term)
                try Task.checkCancellation()
                guard key == filterKey else { return }
                filteredPreview = (key, result)
            } catch {
                // A newer query, analysis, or navigation supersedes this search.
            }
        }
        .onChange(of: preview.completedRequestID) { _ in
            previewPage = 0
            preferencesBySource = preview.completedRequestID == nil ? [:] :
                FreshReviewInput.restored(savedChoices, to: preview.tableRows.map { ($0.id, $0.item.mediaIdentity) })
            restoredSources = Set(preferencesBySource.keys)
            clearInspection()
            editingOverride = false
            overrideEdit = nil
        }
        .sheet(isPresented: $editingOverride, onDismiss: { overrideEdit = nil; clearInspection() }) {
            overrideEditor
        }
        .onDisappear { work?.cancel(); clearPendingDrop(); clearBatchReview(); clearInspection() }
    }

    private var downloadInputControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Links or search terms").font(.headline)
                Spacer()
                Button("Paste") {
                    guard canStageExternalInput else { return }
                    receiveExternalInput(NSPasteboard.general.string(forType: .string), webLinkOnly: false)
                }
                .disabled(!canStageExternalInput || pendingDrop != nil)
            }
            TextEditor(text: $input)
                .font(.body)
                .focused($inputFocused)
                .accessibilityLabel("Links or search terms")
                .frame(height: 76)
                .border(Color.secondary.opacity(0.4))
                .disabled(work != nil || !isVisible)
            Text(pendingDrop != nil ? "Reading browser link…" : "Drop a browser link here")
                .font(.callout)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity)
                .padding(6)
                .background(dropTargeted ? Color.accentColor.opacity(0.15) : Color.clear)
                .contentShape(Rectangle())
                .onDrop(of: [.url], isTargeted: $dropTargeted, perform: acceptBrowserDrop)
                .confirmationDialog("Replace the current Download input?", isPresented: $confirmingStagedInput,
                                    titleVisibility: .visible, presenting: stagedExternalInput) { text in
                    Button("Replace Input") {
                        let isCurrent = stagedExternalInput == text
                        stagedExternalInput = nil
                        guard isCurrent, isVisible, work == nil, !readiness.isChecking else { return }
                        stageExternalInput(text)
                    }
                    Button("Cancel", role: .cancel) { stagedExternalInput = nil }
                } message: { _ in
                    Text("This replaces the current links, search terms, and staged groups. Nothing starts until you choose Analyse.")
                }
        }
    }

    private var canStageExternalInput: Bool {
        canUseHistoryInput && !confirmingHistoryInput && !confirmingStagedInput && !checkingDownloadFolder
    }

    private func clearPendingDrop() {
        let load = dropLoad
        pendingDrop = nil
        dropLoad = nil
        load?.cancel()
    }

    private func dismissStagedInput() {
        confirmingStagedInput = false
        stagedExternalInput = nil
    }

    private func acceptBrowserDrop(_ providers: [NSItemProvider]) -> Bool {
        guard canStageExternalInput, pendingDrop == nil, providers.count == 1,
              let item = providers.first, item.canLoadObject(ofClass: NSURL.self) else { return false }
        let ticket = UUID()
        pendingDrop = ticket
        dropLoad = item.loadObject(ofClass: NSURL.self) { value, _ in
            let text = (value as? NSURL)?.absoluteString
            Task { @MainActor in
                guard pendingDrop == ticket else { return }
                pendingDrop = nil
                dropLoad = nil
                guard canStageExternalInput else { return }
                receiveExternalInput(text, webLinkOnly: true)
            }
        }
        return true
    }

    private func receiveExternalInput(_ value: String?, webLinkOnly: Bool) {
        guard canStageExternalInput else { return }
        do {
            let text = try PreviewState.stagedInput(value ?? "", webLinkOnly: webLinkOnly)
            if historyInputAction == .use && historyReviewInput == nil {
                stageExternalInput(text)
            } else {
                stagedExternalInput = text
                confirmingStagedInput = true
            }
        } catch let issue as PreviewState.InputIssue {
            if issue == .empty {
                status = webLinkOnly ? "The dropped link couldn’t be read." : "The clipboard has no links or search text."
            } else {
                status = issue.message
            }
        } catch {
            status = "The input couldn’t be read."
        }
    }

    private func stageExternalInput(_ text: String) {
        stageReviewInput(text, message: "Input ready. Choose Analyse, or split it into review groups if needed.")
    }

    private func selectDownloadRows(_ selected: Set<UUID>, onPage page: Set<UUID>) {
        preview.selectVisible(selected, visible: page)
        forceCandidate = nil
        clearBatchReview()
    }

    @MainActor
    private func receiveDownloadFolder(
        _ folderRequest: DownloadFolderRequest, forcedReview: ReviewedTransfer.ConfirmedBatch? = nil
    ) async {
        let forceVerified = forcedReview != nil
        guard isVisible, review != nil, !transferring, !checkingDownloadFolder, !confirming,
              batchReviewTask == nil, preferences.subtitlesAreValid, !needsMediaTools(forceVerified: forceVerified),
              !forceVerified || batchReview == forcedReview else { return }
        if case .picked(let result) = folderRequest, case .failure = result {
            status = "The download folder couldn’t be opened."
            return
        }
        let selected = preview.selected
        guard let request = preview.completedRequestID, let id = selected.first, canActOnVisibleSelection(selected),
              let item = preview.item(withID: id) else { return }
        checkingDownloadFolder = true
        defer { checkingDownloadFolder = false }
        let checkedFolder: (URL, TransferDestination.ConfirmedParent)
        do {
            switch folderRequest {
            case .picked(let result):
                let url = try result.get()
                checkedFolder = try await Task.detached(priority: .utility) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return (url, try TransferDestination.confirmParent(url))
                }.value
            case .saved(let data):
                guard data == defaultFolderChoice, let folder = TransferDestination.DefaultFolder.restore(data) else { return }
                checkedFolder = try await Task.detached(priority: .utility) { try folder.recheck() }.value
                guard data == defaultFolderChoice else { return }
            }
        } catch {
            guard !Task.isCancelled, preview.completedRequestID == request, preview.selected == selected,
                  review != nil, isVisible, !transferring else { return }
            if case .saved = folderRequest {
                status = "The default folder changed or isn’t available. Reconnect the drive, choose another folder, or update Settings."
            } else {
                status = "The download folder isn’t available. Reconnect the drive or choose another folder."
            }
            return
        }
        guard !Task.isCancelled, isVisible, review != nil, !transferring, !confirming, preview.completedRequestID == request,
              preview.selected == selected, batchReviewTask == nil, canActOnVisibleSelection(selected), preferences.subtitlesAreValid,
              !needsMediaTools(forceVerified: forceVerified) else { return }
        let (parent, confirmedParent) = checkedFolder
        if selected.count > 1 {
            guard let batchReview, Set(batchReview.sources) == selected,
                  (forceVerified ? batchReview == forcedReview && batchReview.review.existing > 0 :
                    batchReview.review.readyCount > 0) else { return }
            proposed = TransferIntent(source: id, name: "\(selected.count) selected items", parent: parent, confirmedParent: confirmedParent,
                force: forceVerified, batch: batchReview, preferences: preferences,
                overrides: preferencesBySource.filter { selected.contains($0.key) },
                hiddenSelectionCount: visiblePreview.map { preview.hiddenSelectionCount(visible: $0.ids) } ?? 0)
        } else {
            guard !forceVerified else { return }
            proposed = TransferIntent(source: id, name: item.title, parent: parent, confirmedParent: confirmedParent,
                                      preferences: preferencesBySource[id] ?? preferences)
        }
        confirming = true
    }

    private func confirmDownload(_ intent: TransferIntent) {
        let hiddenNow = visiblePreview.map { preview.hiddenSelectionCount(visible: $0.ids) } ?? 0
        guard isVisible, !transferring, !checkingDownloadFolder, let review, batchReviewTask == nil, preview.selected == intent.selection,
              canActOnVisibleSelection(intent.selection), hiddenNow == intent.hiddenSelectionCount else { return }
        if let batch = intent.batch {
            guard batchReview == batch, !needsMediaTools(forceVerified: intent.force) else { return }
        }
        transferring = true
        runningBatch = intent.batch != nil
        review.yield(intent)
    }

    #if DEBUG
    private func showSmokeReview() {
        if let fixture = try? NativeWindowSmoke.makeDownloadReview() {
            preview = fixture
            status = "Synthetic review results."
        }
    }

    @MainActor
    private func runDownloadWorkspaceSmoke() async {
        guard NativeWindowSmoke.workspaceDownloadEnabled else { return }
        for _ in 0..<2 {
            guard let request = await NativeWindowSmoke.nextWorkspaceDownload(),
                  await runWorkspaceDownload(request) else { return }
        }
    }

    @MainActor
    private func runWorkspaceDownload(_ request: NativeWindowSmoke.WorkspaceDownload) async -> Bool {
        // The hosted fixture supplies the picker result; the workspace still
        // runs Analysis and its normal selection, confirmation and transfer code.
        input = request.input
        updateInputs(request.input)
        analyse()
        for _ in 0..<200 {
            if (smokeFolderControlMounted && review != nil) || work == nil || Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let ids = Set(preview.tableRows.map(\.id))
        guard !Task.isCancelled, smokeFolderControlMounted, review != nil, ids.count == request.count else {
            work?.cancel()
            NativeWindowSmoke.finishWorkspaceDownload(nil)
            return false
        }
        selectDownloadRows(ids, onPage: ids)
        if request.count > 1 {
            checkSelectedDownloads()
            await batchReviewTask?.value
            guard batchReview?.review.readyCount == request.count else { return false }
        }
        await receiveDownloadFolder(.picked(.success(request.parent)))
        guard confirming, let intent = proposed, intent.selection == ids, !transferring else {
            NativeWindowSmoke.finishWorkspaceDownload(nil)
            return false
        }
        confirming = false
        confirmDownload(intent)
        for _ in 0..<300 {
            if work == nil || Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard !Task.isCancelled, work == nil else {
            work?.cancel()
            NativeWindowSmoke.finishWorkspaceDownload(nil)
            return false
        }
        if request.count > 1 {
            for _ in 0..<480 {
                if NativeWindowSmoke.batchClearFinished || Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard !Task.isCancelled, NativeWindowSmoke.batchClearFinished else { return false }
            batchRun = nil
        }
        showSmokeReview()
        if request.count == 1 { NativeWindowSmoke.finishWorkspaceDownload(smokeDownloadResult) }
        return true
    }
    #endif

    private func updateInputs(_ value: String) {
        canSplitFailedGroup = false
        if pendingGroupInput == value { pendingGroupInput = nil }
        else {
            inputGroups = []
            pendingGroupInput = nil
        }
        guard value.utf8.count <= PreviewState.maximumGroupedInputBytes else {
            parsedInputs = []
            inputIssue = .tooLarge
            return
        }
        let inputs = PreviewState.inputs(from: value)
        parsedInputs = inputs
        inputIssue = PreviewState.inputIssue(inputs)
    }

    private var historyInputAction: PreviewState.HistoryInputAction {
        PreviewState.historyInputAction(input: input, hasInputGroups: !inputGroups.isEmpty,
            isBusy: !isVisible || work != nil || readiness.isChecking || pickingFolder || confirming)
    }

    private var canUseHistoryInput: Bool { historyInputAction != .unavailable }

    private func useHistoryInput(_ suggestion: FreshReviewInput) {
        guard canUseHistoryInput, historyReviewInput == suggestion, !suggestion.links.isEmpty else { return }
        let text = suggestion.links.joined(separator: "\n")
        if text.utf8.count > PreviewState.maximumGroupedInputBytes {
            status = "Too many History links to stage at once. Use individual attempts instead."
            return
        }
        let next = PreviewState.inputIssue(suggestion.links) == nil
            ? "Choose Authentication if needed, then Analyse."
            : "Choose Split Input for Review to stage smaller groups."
        stageReviewInput(text, message: "History input ready. \(next) No download has started.",
                         choices: suggestion.choices)
    }

    private func stageReviewInput(_ text: String, message: String, choices: [String: TransferPreferences] = [:]) {
        historyReviewInput = nil
        savedChoices = choices
        input = text
        pendingGroupInput = nil
        updateInputs(input)
        clearBatchReview()
        forceCandidate = nil
        preview = PreviewState()
        previewQuery = ""
        authentication.clearChoice()
        status = message
        inputFocused = true
    }

    private var canOfferInputGrouping: Bool {
        switch inputIssue {
        case .some(.tooMany(_)): return true
        case .some(.tooLarge):
            return input.utf8.count > PreviewState.maximumInputBytes && input.utf8.count <= PreviewState.maximumGroupedInputBytes
        default: return false
        }
    }

    private func loadInputGroup(_ index: Int) {
        guard work == nil, inputGroups.indices.contains(index) else { return }
        canSplitFailedGroup = false
        let lines = inputGroups[index]
        let text = lines.joined(separator: "\n")
        selectedInputGroup = index
        if input != text {
            pendingGroupInput = text
            input = text
        }
        parsedInputs = lines
        inputIssue = nil
        clearBatchReview()
        forceCandidate = nil
        preview = PreviewState()
        previewQuery = ""
        status = "Review this group, then choose Analyse. Other groups won’t run automatically."
    }

    private func splitFailedGroup() {
        guard work == nil, canSplitFailedGroup, let smaller = PreviewState.smallerGroups(parsedInputs) else { return }
        if inputGroups.indices.contains(selectedInputGroup), inputGroups[selectedInputGroup] == parsedInputs {
            inputGroups.replaceSubrange(selectedInputGroup...selectedInputGroup, with: smaller)
        } else {
            inputGroups = smaller
            selectedInputGroup = 0
        }
        loadInputGroup(selectedInputGroup)
    }

    private func analyse() {
        guard isVisible, let base = service, work == nil, let route = connection.configuration,
              inputIssue == nil, readiness.beginReview() else { return }
        let service = base.using(route, authentication: authentication)
        clearPendingDrop()
        clearBatchReview()
        batchRun = nil
        canSplitFailedGroup = false
        // Explicit opt-in for one worker scope; a new Analyse starts public.
        let cookieExport = authentication.importedFile
        let usedSavedCompanion = authentication.useSavedCompanion
        authentication.clearChoice()
        let inputs = parsedInputs
        mediaToolNotice = nil
        reviewedMediaTools = nil
        preview = PreviewState()
        previewQuery = ""
        status = "Analysing…"
        analysisCount = 0
        work = Task { @MainActor in
            let scoped = cookieExport?.startAccessingSecurityScopedResource() ?? false
            defer {
                if scoped { cookieExport?.stopAccessingSecurityScopedResource() }
                review?.finish()
                review = nil
                inspectReviewed = nil
                clearInspection()
                proposed = nil
                forceCandidate = nil
                confirming = false
                transferring = false
                transferProgress = nil
                batchProgress = nil
                batchRun?.finish()
                batchPause = nil
                pauseRequested = false
                batchPaused = false
                stopControl = nil
                stopPending = false
                discardingReview = false
                runningBatch = false
                analysisCount = nil
                work = nil
                readiness.endReview()
            }
            do {
                let result: PreviewState
                let discovered: @MainActor @Sendable (Int) -> Void = { count in
                    if !Task.isCancelled { analysisCount = count }
                }
                if let journal {
                    result = try await service.withReviewedPreview(inputs, discovered: discovered) { value, owner in
                        analysisCount = nil
                        preview = value.state
                        reviewedMediaTools = value.mediaToolsPresent
                        if let tools = value.mediaToolsPresent, tools["ffmpeg"] != true || tools["ffprobe"] != true {
                            mediaToolNotice = DownloadReadiness.mediaToolResult(tools)
                        }
                        guard value.state.stage == .ready, !value.state.tableRows.isEmpty else { return value.state }
                        if value.supportsInspection { inspectReviewed = { try await value.inspect($0, using: owner) } }
                        status = "Review the results and select the items to download."
                        let choices = AsyncStream<TransferIntent>(bufferingPolicy: .bufferingNewest(1)) { review = $0 }
                        for await intent in choices {
                            try Task.checkCancellation()
                            guard preview.selected == intent.selection else {
                                transferring = false
                                continue
                            }
                            status = "Checking download history…"
                            forceCandidate = nil
                            let scoped = intent.parent.startAccessingSecurityScopedResource()
                            defer { if scoped { intent.parent.stopAccessingSecurityScopedResource() } }
                            if let batch = intent.batch {
                                let pause = BatchPause()
                                batchPause = pause
                                let selected = intent.selection
                                let rows = value.state.tableRows.filter { selected.contains($0.id) }
                                let currentRun = BatchRun(items: zip(rows, batch.review.decisions).map { row, decision in
                                    .init(id: row.id, title: row.item.title,
                                          initial: .init(decision: decision, forceVerified: intent.force),
                                          mediaIdentity: TransferJournal.reviewedMediaIdentity(row.item.mediaIdentity),
                                          choice: intent.overrides[row.id])
                                })
                                batchRun = currentRun
                                review?.finish()
                                review = nil
                                let result = try await ReviewedTransfer.batch(selection: preview, preview: value,
                                    owner: owner, parent: intent.parent, journal: journal, confirmed: batch, preferences: intent.preferences,
                                    overrides: intent.overrides, forceVerified: intent.force, confirmedParent: intent.confirmedParent,
                                    pause: pause, run: currentRun, batchPaused: {
                                        guard !stopPending else { return }
                                        batchPaused = true
                                        status = "Batch paused."
                                    },
                                    itemStarted: { index, count, stop in
                                        stopControl = stop
                                        transferProgress = nil
                                        status = "Downloading item \(index) of \(count)…"
                                    }, itemUpdated: { update in
                                        batchRun?.apply(update)
                                    }, batchProgress: { update in
                                        if batchProgress != nil {
                                            transferProgress = nil
                                            stopControl = nil
                                            if !stopPending {
                                                if update.remaining == 0 {
                                                    batchPaused = false
                                                    pauseRequested = false
                                                    status = "Finishing batch…"
                                                } else {
                                                    status = batchPaused ? "Batch paused." : "Checking the next item…"
                                                }
                                            }
                                        }
                                        batchProgress = update
                                    }, progress: { transferProgress = $0 })
                                status = "Batch finished: \(result.summary)."
                                break
                            }
                            let stop = TransferStop(owner: owner)
                            do {
                                let result = try await ReviewedTransfer.one(
                                    selection: preview, sourceID: intent.source, preview: value, owner: owner,
                                    parent: intent.parent, journal: journal, force: intent.force, preferences: intent.preferences,
                                    confirmedParent: intent.confirmedParent, stop: stop,
                                    started: { admission in
                                        review?.finish()
                                        review = nil
                                        stopControl = stop
                                        status = admission == .missing ?
                                            "Previously downloaded — file missing. Downloading again…" : "Downloading…"
                                    }, progress: { transferProgress = $0 }
                                )
                                status = result.warnings.isEmpty ? "Download complete. See History." :
                                    "Download complete with warnings. See History."
                                #if DEBUG
                                if NativeWindowSmoke.workspaceDownloadEnabled { smokeDownloadResult = result }
                                #endif
                                break
                            } catch let held as ReviewedTransfer.Held {
                                switch held.reason {
                                case .existing:
                                    status = "Skipped: the previously downloaded file is verified."
                                    forceCandidate = intent
                                case .storageUnavailable:
                                    status = "Storage unavailable. Reconnect the original drive and try again."
                                case .needsVerification:
                                    status = "The previous file couldn’t be verified. No new download was started."
                                case .active:
                                    status = "This item already has an active transfer."
                                case .verificationBusy:
                                    status = "Another file verification is running. Try again shortly."
                                case .new, .missing, .forced:
                                    throw BackendError.malformedFrame
                                }
                                transferring = false
                            }
                        }
                        try Task.checkCancellation()
                        return value.state
                    }
                    if transferring { return }
                } else {
                    result = try await service.analyse(inputs, discovered: discovered)
                }
                try Task.checkCancellation()
                preview = result
                switch result.stage {
                case .ready: status = result.tableRows.isEmpty ? "No media found." : "\(result.tableRows.count) items ready to review."
                case .cancelled: status = "Analysis cancelled."
                default:
                    if result.failure == .authenticationRequired {
                        showingAuthentication = true
                        status = usedSavedCompanion
                            ? "The saved YouTube session couldn’t be used. Start a new capture under Set Up YouTube Companion, or choose another authorized authentication method, then analyse again."
                            : "This source requires a signed-in session. Choose an authorized method under Authentication, then analyse again."
                    } else if result.failure == .operationFailed("auth.companion_scope") {
                        showingAuthentication = true
                        status = "Companion is only for HTTPS YouTube links and Watch Later. Separate other inputs or choose another authentication method."
                    } else if result.failure == .operationFailed("analysis.capacity") {
                        status = "Too many results for one preview. Try fewer inputs or a smaller playlist."
                        canSplitFailedGroup = inputs.count > 1
                    } else {
                        status = "Analysis failed. Check the input, connection, and worker settings."
                    }
                }
            } catch let stopped as ReviewedTransfer.BatchInterrupted {
                status = stopped.message
                if stopped.needsAuthentication { showingAuthentication = true }
            } catch let issue as PreviewState.InputIssue {
                status = issue.message
            } catch ReviewedTransfer.PreparationFailure.mediaToolsUnavailable {
                status = "The requested format needs FFmpeg and FFprobe. No download was started."
            } catch BackendError.authenticationRequired {
                showingAuthentication = true
                status = "Authentication was not accepted. Choose an authorized method and analyse again. Files from any started attempt were kept."
            } catch {
                if transferring {
                    if Task.isCancelled || (error as? BackendError) == .cancelled {
                        status = stopControl == nil ? "Download preparation cancelled." :
                            "Transfer interrupted. Files were kept; see History."
                    } else if (error as? BackendError) == .timeout {
                        status = "The transfer stopped reporting progress. Files were kept; see History."
                    } else if (error as? BackendError) == .operationFailed("download.audio_language_unavailable") {
                        status = "The required audio language is no longer available. Check the item again or choose Automatic Audio."
                    } else if (error as? BackendError) == .operationFailed("download.stream_unavailable") {
                        status = "The selected stream is no longer available or compatible. Check the item again or use automatic stream selection."
                    } else if ReviewedTransfer.destinationUnavailable(error) {
                        status = "The download folder changed or became unavailable. Reconnect the original drive or choose another folder. Files were kept."
                    } else {
                        status = "Transfer didn’t finish. Check the destination and see History for any saved attempt."
                    }
                } else {
                    if Task.isCancelled {
                        status = discardingReview ? "Review discarded. Analyse again to start a new review." : "Analysis cancelled."
                    } else if (error as? BackendError) == .timeout {
                        status = "Analysis stopped reporting results. Check the connection or try a smaller group."
                        canSplitFailedGroup = inputs.count > 1
                    } else {
                        status = "Analysis couldn’t finish. Check the worker setup and try again."
                    }
                }
            }
        }
    }

    private var cancelLabel: String {
        if runningBatch { return "Stop Batch" }
        if transferring { return stopControl == nil ? "Cancel Check" : "Stop Transfer" }
        return review == nil ? "Cancel" : "Discard Review"
    }

    private var selectionNeedsMediaTools: Bool {
        needsMediaTools(forceVerified: false)
    }

    private func needsMediaTools(forceVerified: Bool) -> Bool {
        if let batchReview, Set(batchReview.sources) == preview.selected {
            return zip(batchReview.sources, batchReview.review.decisions).contains { id, decision in
                decision.permitsDownload(forceVerified: forceVerified) &&
                    (preferencesBySource[id] ?? preferences).requiresUnavailableMediaTools(reviewedMediaTools)
            }
        }
        return preview.selected.contains { id in
            (preferencesBySource[id] ?? preferences).requiresUnavailableMediaTools(reviewedMediaTools)
        }
    }

    @MainActor
    private func clearBatchReview() {
        batchReviewTask?.cancel()
        batchReviewTask = nil
        batchReview = nil
        batchArchiveLabels = [:]
        batchReviewStatus = nil
    }

    @MainActor
    private func chooseDownloadFolder(forceVerified: Bool = false, saved: Data? = nil) {
        guard isVisible, review != nil, !checkingDownloadFolder, !pickingFolder, !confirming else { return }
        if forceVerified {
            guard let batchReview, batchReview.review.existing > 0, Set(batchReview.sources) == preview.selected,
                  !needsMediaTools(forceVerified: true) else { return }
            forcedFolderReview = batchReview
            pickingFolder = true
            return
        }
        forcedFolderReview = nil
        if preview.selected.count > 1 {
            if let batchReview, Set(batchReview.sources) == preview.selected {
                if let message = batchReview.review.emptyActionMessage {
                    batchReviewStatus = message
                    return
                }
            } else {
                checkSelectedDownloads(thenChooseFolder: true, saved: saved)
                return
            }
        }
        if let saved {
            Task { @MainActor in await receiveDownloadFolder(.saved(saved)) }
        } else {
            pickingFolder = true
        }
    }

    @MainActor
    private func checkSelectedDownloads(thenChooseFolder: Bool = false, continueReview: Bool = false, saved: Data? = nil) {
        guard let journal, preview.selected.count > 1, batchReviewTask == nil,
              !transferring, let request = preview.completedRequestID else { return }
        let selected = preview.selected
        let rows = preview.tableRows.filter { selected.contains($0.id) }
        let sources = rows.map(\.id)
        let identities = rows.map { $0.item.mediaIdentity }
        let previous = batchReview.flatMap { current -> ArchiveBatchReview? in
            guard continueReview, current.request == request, current.sources == sources,
                  current.review.deferred > 0 else { return nil }
            return current.review
        }
        if previous == nil { clearBatchReview() }
        batchReviewStatus = previous == nil ? "Checking the selected downloads…" : "Checking more files in this selection…"
        batchReviewTask = Task { @MainActor in
            do {
                let checked = try await journal.reviewBatch(identities, continuing: previous)
                guard !Task.isCancelled, preview.completedRequestID == request, preview.selected == selected else { return }
                batchReview = .init(request: request, sources: sources, review: checked)
                batchArchiveLabels = Dictionary(uniqueKeysWithValues: zip(sources, checked.labels))
                batchReviewStatus = checked.emptyActionMessage ?? "Archive review only. No downloads were started."
                if thenChooseFolder, checked.readyCount > 0, review != nil, !transferring,
                   preferences.subtitlesAreValid, !selectionNeedsMediaTools,
                   canActOnVisibleSelection(selected) {
                    batchReviewTask = nil
                    chooseDownloadFolder(saved: saved)
                }
            } catch {
                guard !Task.isCancelled else { return }
                batchReviewStatus = "The archive check couldn’t finish. No downloads were started."
            }
            batchReviewTask = nil
        }
    }

    private func stopWork() {
        guard isVisible, !stopPending else { return }
        if !transferring, review != nil {
            stopPending = true
            discardingReview = true
            status = "Discarding review…"
            // An authenticated review can contain account-only titles. Clear
            // them immediately, not after the worker finishes shutting down.
            preview = PreviewState()
            previewQuery = ""
            forceCandidate = nil
            proposed = nil
            confirming = false
            pickingFolder = false
            forcedFolderReview = nil
            clearBatchReview()
            work?.cancel()
            return
        }
        if runningBatch {
            // A per-item stop can race the boundary between two items. Cancel
            // the owning sequence so no later transfer can start.
            stopPending = true
            status = "Stopping batch…"
            work?.cancel()
            return
        }
        guard transferring, let stopControl else {
            if transferring {
                stopPending = true
                status = "Cancelling download preparation…"
            }
            work?.cancel()
            return
        }
        stopPending = true
        Task { @MainActor in
            let result = await stopControl.request()
            guard self.stopControl === stopControl else { return }
            switch result {
            case .requested: status = "Stopping transfer…"
            case .finished: status = "Waiting for the final transfer result…"
            case .retry: status = "Transfer state changed. Try Stop Transfer again."; stopPending = false
            case .notReady, .unavailable: work?.cancel()
            }
        }
    }

    private func transferRateLabel(_ update: TransferProgressSnapshot) -> String {
        let bytes = ByteCountFormatter.string(fromByteCount: update.downloadedBytes, countStyle: .file)
        guard update.bytesPerSecond > 0 else { return bytes }
        let rate = ByteCountFormatter.string(fromByteCount: update.bytesPerSecond, countStyle: .file)
        return "\(bytes) · \(rate)/s"
    }
}
