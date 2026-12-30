import SwiftUI
import UniformTypeIdentifiers

struct TransferHistoryWorkspace: View {
    let journal: TransferJournal?
    @ObservedObject var library: LibraryStore
    var reviewAgain: ((FreshReviewInput) -> Void)? = nil
    @State private var records: [TransferJournal.Record] = []
    @State private var results: [TransferJournal.Record] = []
    @State private var sharedEntries: [UUID: SharedArchiveReader.HistoryEntry] = [:]
    @State private var attemptOrdinals: [UUID: Int] = [:]
    @State private var sharedHistoryLimited = false
    @State private var sharedHistoryUnavailable = false
    @State private var savedBatches = TransferJournal.SavedBatchReceipts()
    @State private var batchListPage = 0
    @State private var batchScope: UUID?
    @State private var unreadableCount = 0
    @State private var query = ""
    @State private var status = Status.loading
    @State private var selection: UUID?
    @State private var page = 0
    @State private var relinkTarget: UUID?
    @State private var sharedRelinkTarget: SharedArchiveReader.HistoryEntry?
    @State private var folderRelinkTarget: TransferJournal.Record?
    @State private var pickingRelink = false
    @State private var relinking = false
    @State private var relinkMessage: String?
    @State private var filter = Filter.all
    @State private var checking = false
    @State private var importing = false
    @State private var fileCheck: FileCheck?
    @State private var fileWork: Task<Void, Never>?
    @State private var searchWork: Task<Void, Never>?
    @State private var refreshWork: Task<Void, Never>?
    @State private var resolvedSearch: SearchKey?
    @State private var batchSuggestion: FreshReviewInput?
    @State private var confirmingBatchReview = false
    @State private var recoveryWork: Task<Void, Never>?
    @State private var recoveryNotice: String?

    private enum Status { case loading, ready, failed }
    private enum Filter: String, CaseIterable, Sendable {
        case all = "All attempts", completed = "Completed", pending = "Pending", interrupted = "Interrupted", failed = "Failed"

        var state: TransferJournal.Record.State? {
            switch self {
            case .all: return nil
            case .completed: return .completed
            case .pending: return .pending
            case .interrupted, .failed: return .interrupted
            }
        }

        var failedOnly: Bool? {
            switch self {
            case .failed: return true
            case .interrupted: return false
            default: return nil
            }
        }
    }
    private struct FileCheck {
        let id: UUID
        let message: String
        var evidence: TransferDestination.ArchiveEvidence? = nil
    }
    private struct SearchKey: Equatable {
        let query: String
        let filter: Filter
        let batchID: UUID?
    }

    private var searchKey: SearchKey { SearchKey(query: query, filter: filter, batchID: batchScope) }

    private var scopedReceipt: BatchReceipt? {
        guard let id = batchScope else { return nil }
        return savedBatches.receipts.first { $0.id == id }
    }

    private var savedBatchControls: some View {
        let receipts = savedBatches.receipts
        let count = savedBatches.choicePageCount
        let shownPage = min(batchListPage, max(0, count - 1))
        return VStack(alignment: .leading, spacing: 6) {
            if let latestBatch = receipts.first, latestBatch.id == savedBatches.latestID {
                Text("Last batch (\(latestBatch.state.rawValue)): \(latestBatch.summary)").foregroundColor(.secondary)
            }
            if !receipts.isEmpty {
                HStack {
                    Menu("Batch Scope") {
                        Button("Full History") { batchScope = nil }
                        ForEach(savedBatches.choicePage(shownPage), id: \.self) { index in
                            let receipt = receipts[index]
                            Button(batchLabel(receipt, at: index)) { batchScope = receipt.id }
                        }
                    }
                    .fixedSize()
                    Text(scopedReceipt.map { $0.started.formatted(date: .abbreviated, time: .shortened) } ?? "Full History")
                        .foregroundColor(.secondary)
                }
                .disabled(checking || importing || relinking)
                if count > 1 {
                    HStack {
                        Button("Newer Batch Choices") { batchListPage = shownPage - 1 }.disabled(shownPage == 0)
                        Text("Batch choices \(shownPage + 1) of \(count)").foregroundColor(.secondary)
                        Button("Older Batch Choices") { batchListPage = shownPage + 1 }.disabled(shownPage + 1 == count)
                    }
                }
            }
            if let receipt = scopedReceipt, receipt.id != savedBatches.latestID {
                Text("Selected batch (\(receipt.state.rawValue)): \(receipt.summary)").foregroundColor(.secondary)
            }
            if savedBatches.unreadableCount > 0 {
                Text("\(savedBatches.unreadableCount) saved batch summaries couldn’t be read and were left unchanged.")
                    .foregroundColor(.secondary)
            }
        }
    }

    private func batchLabel(_ receipt: BatchReceipt, at position: Int) -> String {
        let date = receipt.started.formatted(date: .abbreviated, time: .shortened)
        let name = receipt.id == savedBatches.latestID ? "Last Batch" :
            receipt.id == savedBatches.previousID ? "Previous Batch" : "Batch \(position + 1)"
        return "\(name) — \(date) · \(receipt.selectedCount) items"
    }

    var body: some View {
        let searchIsCurrent = resolvedSearch == searchKey
        let visible = TransferJournal.Record.page(page, of: results)
        let pageCount = TransferJournal.Record.pageCount(for: results.count)
        let selected = searchIsCurrent ? visible.first { $0.id == selection } : nil
        let selectedShared = selected.flatMap { sharedEntries[$0.id] }
        let selectedEvidence = selected.flatMap { record in
            fileCheck?.id == record.id ? fileCheck?.evidence : nil
        }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("History").font(.title2.bold())
                Spacer()
                Button("Refresh", action: startRefresh)
                    .disabled(status == .loading || journal == nil || relinking || checking || importing)
            }
            Text("Native transfer attempts and recent completed downloads from earlier versions.")
                .foregroundColor(.secondary)
            switch status {
            case .loading:
                ProgressView("Reading transfer records…")
            case .failed:
                Text("Transfer records couldn’t be read. No records or downloaded files were changed.")
            case .ready:
                savedBatchControls
                if let receipt = scopedReceipt, receipt.state != .running, let reviewAgain {
                    Button("Review Unfinished Items…") { prepareBatchReview(receipt) }
                        .disabled(checking || importing || relinking || recoveryWork != nil || confirmingBatchReview)
                        .help("Uses failed, interrupted and unattempted items across the saved batch, not just this page or search.")
                        .confirmationDialog("Prepare a fresh review from History?", isPresented: $confirmingBatchReview,
                                            titleVisibility: .visible, presenting: batchSuggestion) { suggestion in
                            if !suggestion.links.isEmpty {
                                Button("Continue to Download") {
                                    guard batchScope == receipt.id, batchSuggestion == suggestion else { return }
                                    batchSuggestion = nil
                                    reviewAgain(suggestion)
                                }
                            }
                            Button(suggestion.links.isEmpty ? "OK" : "Cancel", role: .cancel) { batchSuggestion = nil }
                        } message: { suggestion in
                            Text("\(suggestion.links.count) links can be rebuilt. Repeated links omitted: \(suggestion.duplicateLinkCount). Original link required: \(suggestion.missingLinkCount). Items an interrupted batch did not attempt are included when it saved them, even if you cancelled them. Choices saved for individual items are offered again after analysis. This won’t reuse sign-in or resume partial files.")
                        }
                }
                if let recoveryNotice { Text(recoveryNotice).foregroundColor(.secondary) }
                if sharedHistoryUnavailable {
                    Text("The shared archive couldn’t be read. Native transfer attempts are still shown.")
                        .foregroundColor(.secondary)
                }
                if sharedHistoryLimited {
                    Text("Showing up to 500 recent shared archive entries.").foregroundColor(.secondary)
                }
                if unreadableCount > 0 {
                    Text("\(unreadableCount) transfer records couldn’t be read and were left unchanged.")
                        .foregroundColor(.secondary)
                }
                if records.isEmpty {
                    Text(batchScope != nil ? "No attempts are linked to this receipt." :
                            (unreadableCount > 0 ? "No readable transfer attempts." : "No transfer attempts yet."))
                        .foregroundColor(.secondary)
                } else {
                    HStack {
                        TextField("Search History", text: $query)
                            .accessibilityLabel("Search History")
                        Picker("Status", selection: $filter) {
                            ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .fixedSize()
                    }
                    if !searchIsCurrent {
                        ProgressView("Searching History…")
                    } else if results.isEmpty {
                        Text(batchScope == nil || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || filter != .all ?
                             "No transfer records match your search." : "No attempts are linked to this receipt.")
                            .foregroundColor(.secondary)
                    } else {
                        if pageCount > 1 {
                            HStack {
                                Button("Previous Page") { changePage(to: page - 1) }.disabled(page == 0)
                                Text("Page \(page + 1) of \(pageCount) · \(results.count) results").foregroundColor(.secondary)
                                Button("Next Page") { changePage(to: page + 1) }.disabled(page + 1 >= pageCount)
                            }
                            .disabled(checking || importing || relinking)
                        }
                        Table(visible, selection: $selection) {
                            TableColumn("Item") { record in
                                Text(record.itemLabel)
                                    .help(record.itemLabel)
                                    #if DEBUG
                                    .onAppear { NativeWindowSmoke.recordHistoryRow(record) }
                                    #endif
                            }
                            TableColumn("Status") { record in
                                if let fileCheck, fileCheck.id == record.id, let evidence = fileCheck.evidence {
                                    Text(Self.statusLabel(for: evidence))
                                } else {
                                    Text(sharedEntries[record.id]?.legacy == true ? "Completed — unverified" : record.statusLabel)
                                }
                            }
                            TableColumn("Date") { Text($0.started, style: .date) }
                            TableColumn("Attempt") { record in
                                if let ordinal = attemptOrdinals[record.id] {
                                    Text("#\(ordinal)").accessibilityLabel("Native attempt \(ordinal)")
                                }
                            }
                            TableColumn("Output", value: \.outputLabel)
                        }
                        HStack {
                            if let reviewAgain, let url = selected?.reviewAgainURL {
                                Button("Review Again…") { reviewAgain(.init(links: [url.absoluteString])) }
                                    .disabled(checking || relinking || importing)
                            }
                            Button(fileCheck?.id == selected?.id && fileCheck?.evidence == .unavailable ? "Check Again" : "Check Files") {
                                guard let selected else { return }
                                checking = true
                                fileCheck = nil
                                fileWork = Task { await checkFiles(for: selected.id) }
                            }
                            .disabled(journal == nil || checking || relinking || importing || selected?.state != .completed)
                            Button("Add to Library") {
                                guard let selected else { return }
                                fileCheck = nil
                                importing = true
                                fileWork = Task { await importVerifiedMedia(for: selected.id) }
                            }
                            .disabled(journal == nil || checking || relinking || importing || library.saving || selected?.state != .completed ||
                                      selectedShared?.legacy == true)
                            let useFolder = selectedShared?.candidate.outputSet != nil ||
                                (selectedShared == nil && selected?.canRelinkOutputFolder == true)
                            Button(useFolder ? "Locate Output Folder…" : "Locate Existing File…") {
                                guard let selected else { return }
                                relinkTarget = selected.id
                                sharedRelinkTarget = selectedShared
                                folderRelinkTarget = selectedShared == nil && useFolder ? selected : nil
                                relinkMessage = nil
                                fileCheck = nil
                                pickingRelink = true
                            }
                            .disabled(journal == nil || checking || relinking || importing ||
                                      (!useFolder && selected?.canRelink != true && selectedShared?.candidate.original == nil))
                        }
                    }
                }
            }
            if checking || importing || relinking {
                HStack {
                    ProgressView(relinking ? "Verifying the selected file…" :
                                    (importing ? "Verifying media for Library…" : "Checking recorded files…"))
                    Button("Cancel Check") { fileWork?.cancel() }
                }
            }
            if let fileCheck, fileCheck.id == selected?.id {
                Text(fileCheck.message).foregroundColor(.secondary)
                if let selected, let reviewAgain, let url = selected.missingFileReviewURL(evidence: selectedEvidence) {
                    Button("Review Missing Download…") {
                        guard selection == selected.id, resolvedSearch == searchKey,
                              self.fileCheck?.id == selected.id, self.fileCheck?.evidence == .missing else { return }
                        reviewAgain(.init(links: [url.absoluteString]))
                    }
                    .disabled(checking || relinking || importing || pickingRelink)
                    .help("Prepare a fresh review in Download. Files will be checked again before any transfer.")
                }
            }
            if let relinkMessage { Text(relinkMessage).foregroundColor(.secondary) }
            if status != .ready || results.isEmpty { Spacer() }
        }
        .padding(16)
        .task {
            await refresh()
            #if DEBUG
            await verifyMountedRefreshIfRequested()
            #endif
        }
        .onChange(of: query) { _ in if status == .ready { updateResults() } }
        .onChange(of: filter) { _ in if status == .ready { updateResults() } }
        .onChange(of: batchScope) { _ in
            resetBatchReview()
            if status == .ready { updateResults() }
        }
        .onChange(of: confirmingBatchReview) { presented in
            if !presented { batchSuggestion = nil }
        }
        .onDisappear { fileWork?.cancel(); searchWork?.cancel(); refreshWork?.cancel(); resetBatchReview() }
        .fileImporter(isPresented: $pickingRelink, allowedContentTypes:
            folderRelinkTarget != nil || sharedRelinkTarget?.candidate.outputSet != nil ? [.folder] : [.data]) { result in
            guard let journal, let id = relinkTarget, !relinking else { return }
            let shared = sharedRelinkTarget
            let folder = folderRelinkTarget
            let useFolder = folder != nil || shared?.candidate.outputSet != nil
            relinkTarget = nil
            sharedRelinkTarget = nil
            folderRelinkTarget = nil
            guard case .success(let selected) = result else { return }
            relinking = true
            fileWork = Task { @MainActor in
                let scoped = selected.startAccessingSecurityScopedResource()
                defer {
                    if scoped { selected.stopAccessingSecurityScopedResource() }
                    relinking = false
                    fileWork = nil
                }
                do {
                    if let folder {
                        try await journal.relinkOutputFolder(folder, to: selected)
                    } else if let shared {
                        try await journal.relinkSharedHistory(shared, to: selected)
                    } else {
                        try await journal.relink(id, to: selected)
                    }
                    await refresh()
                    relinkMessage = !useFolder ? "Existing file verified and linked. The file was not moved or copied." :
                        "Output folder verified and linked. No files were moved or copied."
                } catch is CancellationError {
                    return
                } catch TransferJournal.Failure.verifying {
                    relinkMessage = "Another History file check is running. Try again shortly."
                } catch {
                    relinkMessage = !useFolder ? "The selected file couldn’t be verified and linked. The previous location was kept." :
                        "Choose a folder containing every original filename with unchanged contents. The previous location was kept."
                }
            }
        }
    }

    @MainActor
    private func checkFiles(for id: UUID) async {
        defer { checking = false; fileWork = nil }
        guard let journal else { return }
        let message: String
        var evidence: TransferDestination.ArchiveEvidence?
        do {
            if let entry = sharedEntries[id] {
                if entry.legacy {
                    message = "This older record has no file verification evidence. You can add a known file directly in Library."
                    evidence = .unverified
                } else {
                    let checked = try await journal.checkedSharedHistoryFiles(entry)
                    evidence = checked.status
                    message = Self.message(for: checked.status)
                }
            } else {
                let checked = try await journal.checkCompletedFiles(id)
                evidence = checked
                message = Self.message(for: checked)
            }
        } catch TransferJournal.Failure.verifying {
            message = "Another History file check is running. Try again shortly."
        } catch is CancellationError {
            return
        } catch {
            evidence = .unverified
            message = Self.message(for: .unverified)
        }
        if !Task.isCancelled { fileCheck = FileCheck(id: id, message: message, evidence: evidence) }
    }

    @MainActor
    private func importVerifiedMedia(for id: UUID) async {
        defer { importing = false; fileWork = nil }
        guard let journal else { return }
        let message: String
        do {
            let result: HistoryLibraryImport.Result
            if let entry = sharedEntries[id] {
                let checked = try await journal.checkedSharedHistoryFiles(entry)
                result = try await HistoryLibraryImport.addVerified(checked, to: library)
            } else {
                result = try await HistoryLibraryImport.run(id, journal: journal, library: library)
            }
            switch result {
            case .unavailable(let evidence): message = Self.message(for: evidence)
            case .noMedia: message = "No verified audio or video files to add."
            case .saveFailed: message = library.message ?? "The files couldn’t be added to Library."
            case .added: message = "Verified media is available in Library. No files were copied."
            }
        } catch TransferJournal.Failure.verifying {
            message = "Another History file check is running. Try again shortly."
        } catch is CancellationError {
            return
        } catch {
            message = Self.message(for: .unverified)
        }
        if !Task.isCancelled { fileCheck = FileCheck(id: id, message: message) }
    }

    private static func message(for evidence: TransferDestination.ArchiveEvidence) -> String {
        switch evidence {
        case .verified: return "The recorded files were verified."
        case .missing: return "Previously downloaded — files missing. If you moved them, use the available Locate action. Otherwise, start a fresh review or paste the original link in Download."
        case .unavailable: return "Storage unavailable. Reconnect the drive to check again."
        case .unverified: return "The recorded files couldn’t be verified."
        }
    }

    nonisolated static func statusLabel(for evidence: TransferDestination.ArchiveEvidence) -> String {
        switch evidence {
        case .verified: return "Completed — verified"
        case .missing: return "Completed — file missing"
        case .unavailable: return "Storage unavailable"
        case .unverified: return "Completed — unverified"
        }
    }

    @MainActor
    private func changePage(to index: Int) {
        guard index >= 0, index < TransferJournal.Record.pageCount(for: results.count),
              !checking, !importing, !relinking else { return }
        page = index
        selection = nil
        fileCheck = nil
    }

    @MainActor
    private func updateResults(preserving position: (page: Int, selection: UUID?)? = nil) {
        searchWork?.cancel()
        let snapshot = records
        let key = searchKey
        let term = key.query
        let targetFilter = key.filter
        if position == nil {
            page = 0
            selection = nil
            fileCheck = nil
        }
        let targetBatch = key.batchID
        if term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && targetFilter == .all && targetBatch == nil {
            publishResults(snapshot, for: key, preserving: position)
            return
        }
        resolvedSearch = nil
        searchWork = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
                let task = Task.detached(priority: .userInitiated) {
                    try TransferJournal.Record.search(snapshot, query: term, state: targetFilter.state,
                                                      failed: targetFilter.failedOnly, batchID: targetBatch)
                }
                let matched = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                try Task.checkCancellation()
                guard searchKey == key else { return }
                publishResults(matched, for: key, preserving: position)
            } catch {
                // A newer query or a closed History view supersedes this search.
            }
        }
    }

    @MainActor
    private func publishResults(_ matched: [TransferJournal.Record], for key: SearchKey,
                                preserving position: (page: Int, selection: UUID?)?) {
        if let position {
            let restored = TransferJournal.Record.restoredPosition(page: position.page, selection: position.selection, in: matched)
            page = restored.page
            selection = restored.selection
        }
        results = matched
        resolvedSearch = key
        searchWork = nil
    }

    @MainActor
    private func startRefresh() {
        guard refreshWork == nil else { return }
        resetBatchReview()
        refreshWork = Task { @MainActor in
            defer { refreshWork = nil }
            await refresh()
        }
    }

    @MainActor
    private func resetBatchReview() {
        recoveryWork?.cancel()
        recoveryWork = nil
        batchSuggestion = nil
        confirmingBatchReview = false
        recoveryNotice = nil
    }

    @MainActor
    private func prepareBatchReview(_ receipt: BatchReceipt) {
        guard recoveryWork == nil, batchScope == receipt.id, let journal else { return }
        let snapshot = records
        recoveryNotice = nil
        recoveryWork = Task { @MainActor in
            defer { if !Task.isCancelled { recoveryWork = nil } }
            do {
                let plan = try await journal.batchPlan(for: receipt.id)
                let operation = Task.detached(priority: .userInitiated) {
                    try TransferJournal.Record.batchFreshReview(snapshot, receipt: receipt, plan: plan)
                }
                let suggestion = try await withTaskCancellationHandler { try await operation.value }
                    onCancel: { operation.cancel() }
                try Task.checkCancellation()
                guard batchScope == receipt.id else { return }
                if let suggestion {
                    batchSuggestion = suggestion
                    confirmingBatchReview = true
                } else {
                    recoveryNotice = "No unfinished items were found in this saved batch. Unreadable or unrecorded items cannot be recovered here."
                }
            } catch is CancellationError {
                return
            } catch {
                recoveryNotice = "A fresh review couldn’t be prepared. History was not changed."
            }
        }
    }

    @MainActor
    private func refresh() async {
        // Capture before hiding stale rows. A changed query must not inherit a
        // page or selection from another set of results.
        let previousKey = resolvedSearch
        let position = (page: page, selection: selection)
        searchWork?.cancel()
        resolvedSearch = nil
        status = .loading
        fileCheck = nil
        do {
            let snapshot = try await journal?.historySnapshot()
            try Task.checkCancellation()
            let native = snapshot?.records ?? []
            let receipts: TransferJournal.SavedBatchReceipts
            do { receipts = try await journal?.savedBatchReceipts() ?? .init() }
            catch is CancellationError { return }
            catch { receipts = .init(unreadableCount: 1) }
            let shared: SharedArchiveReader.RecentHistory
            do {
                shared = try await journal?.recentSharedHistory() ?? .init()
                sharedHistoryUnavailable = false
            } catch is CancellationError { return }
            catch {
                shared = .init()
                sharedHistoryUnavailable = true
            }
            try Task.checkCancellation()
            let archiveEntries = shared.entries
            let projection = Task.detached(priority: .utility) {
                let merged = Self.merge(native, with: archiveEntries)
                let ordinals = try TransferJournal.Record.attemptOrdinals(native)
                return (merged, ordinals)
            }
            let (merged, ordinals) = try await withTaskCancellationHandler { try await projection.value } onCancel: { projection.cancel() }
            try Task.checkCancellation()
            attemptOrdinals = ordinals
            sharedEntries = merged.sharedEntries
            records = merged.records
            savedBatches = receipts
            if let scoped = batchScope, !receipts.receipts.contains(where: { $0.id == scoped }) { batchScope = nil }
            updateResults(preserving: previousKey == searchKey ? position : nil)
            sharedHistoryLimited = shared.limited
            unreadableCount = snapshot?.unreadableCount ?? 0
            status = .ready
        } catch {
            if !Task.isCancelled { status = .failed }
        }
    }

    #if DEBUG
    @MainActor
    private func verifyMountedRefreshIfRequested() async {
        guard let fixture = NativeWindowSmoke.historyRefreshFixture, status == .ready,
              resolvedSearch == searchKey, page == 0, results.contains(where: { $0.id == fixture.selected }) else { return }
        let originals = results
        selection = fixture.selected
        do {
            try await fixture.setNewerRecordsVisible(true)
            await refresh()
            try await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled, status == .ready, selection == fixture.selected, page == 1,
                  TransferJournal.Record.page(page, of: results).contains(where: { $0.id == fixture.selected }),
                  results.count == originals.count + fixture.added.count else { return }
            guard let temporarySelection = TransferJournal.Record.page(page, of: results).first,
                  fixture.added.contains(temporarySelection.id) else { return }
            selection = temporarySelection.id
            try await fixture.setNewerRecordsVisible(false)
            await refresh()
            try await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled, status == .ready, page == 0, selection == nil, results == originals else { return }
            NativeWindowSmoke.recordHistoryRefresh()
        } catch { /* The enclosing smoke fails without a completion marker. */ }
    }
    #endif

    nonisolated static func merge(_ native: [TransferJournal.Record], with shared: [SharedArchiveReader.HistoryEntry])
        -> (records: [TransferJournal.Record], sharedEntries: [UUID: SharedArchiveReader.HistoryEntry]) {
        let ids = Set(native.map(\.id))
        let outputs = Set(native.filter { $0.state == .completed }.flatMap(\.files))
        var combined = native
        var archivePositions: [UUID: Int] = [:]
        for (index, record) in native.enumerated() {
            if let attempt = record.archiveAttempt { archivePositions[attempt] = index }
        }
        var sharedEntries: [UUID: SharedArchiveReader.HistoryEntry] = [:]
        for entry in shared {
            if let index = archivePositions[entry.id], native[index].matchesShared(entry) {
                if entry.candidate.outputSet != nil {
                    sharedEntries[native[index].id] = entry
                    combined[index].outputFolderRelink = entry.candidate.outputFolderRelink
                } else {
                    combined[index].relink = entry.candidate.relink.map { .init(volumeID: $0.volume, file: $0.file) }
                }
                continue
            }
            guard !ids.contains(entry.id) && !outputs.contains(entry.path) else { continue }
            guard sharedEntries[entry.id] == nil else { continue }
            sharedEntries[entry.id] = entry
            let linkedOutput = entry.candidate.outputFolderRelink.map {
                URL(fileURLWithPath: $0.directory, isDirectory: true)
                    .appendingPathComponent(URL(fileURLWithPath: entry.path).lastPathComponent).path
            }
            let effective = linkedOutput ?? entry.candidate.relink?.path ?? entry.path
            combined.append(.init(id: entry.id, directory: URL(fileURLWithPath: effective).deletingLastPathComponent().path,
                started: entry.completed, state: .completed, files: [effective], reviewedTitle: entry.title))
        }
        return (combined.sorted { $0.started == $1.started ? $0.id.uuidString < $1.id.uuidString : $0.started > $1.started },
                sharedEntries)
    }
}
