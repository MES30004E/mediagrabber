import SwiftUI
import UniformTypeIdentifiers

struct TransferHistoryWorkspace: View {
    let journal: TransferJournal?
    @State private var records: [TransferJournal.Record] = []
    @State private var query = ""
    @State private var status = Status.loading
    @State private var selection: UUID?
    @State private var relinkTarget: UUID?
    @State private var pickingRelink = false
    @State private var relinking = false
    @State private var relinkMessage: String?
    @State private var filter = Filter.all
    @State private var checking = false
    @State private var fileCheck: FileCheck?

    private enum Status { case loading, ready, failed }
    private enum Filter: String, CaseIterable {
        case all = "All attempts", completed = "Completed", pending = "Pending", interrupted = "Interrupted"

        var state: TransferJournal.Record.State? {
            switch self {
            case .all: return nil
            case .completed: return .completed
            case .pending: return .pending
            case .interrupted: return .interrupted
            }
        }
    }
    private struct FileCheck {
        let id: UUID
        let message: String
    }

    var body: some View {
        let results = TransferJournal.Record.matching(records, query: query, state: filter.state)
        let selected = results.first { $0.id == selection }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("History").font(.title2.bold())
                Spacer()
                Button("Refresh") { Task { await refresh() } }
                    .disabled(status == .loading || journal == nil || relinking || checking)
            }
            Text("Native transfer attempts. This is separate from the Python fallback’s history.")
                .foregroundColor(.secondary)
            switch status {
            case .loading:
                ProgressView("Reading transfer records…")
            case .failed:
                Text("Transfer records couldn’t be read. No records or downloaded files were changed.")
            case .ready:
                if records.isEmpty {
                    Text("No native transfer attempts yet.").foregroundColor(.secondary)
                } else {
                    HStack {
                        TextField("Search History", text: $query)
                            .accessibilityLabel("Search History")
                        Picker("Status", selection: $filter) {
                            ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .fixedSize()
                    }
                    if results.isEmpty {
                        Text("No transfer records match your search.")
                            .foregroundColor(.secondary)
                    } else {
                        Table(results, selection: $selection) {
                            TableColumn("Status", value: \.statusLabel)
                            TableColumn("Started") { Text($0.started, style: .date) }
                            TableColumn("Output", value: \.outputLabel)
                        }
                        HStack {
                            Button("Check Files") {
                                guard let selected else { return }
                                checking = true
                                fileCheck = nil
                                Task { await checkFiles(for: selected.id) }
                            }
                            .disabled(journal == nil || checking || relinking || selected?.state != .completed)
                            Button("Locate Existing File…") {
                                relinkTarget = selection
                                relinkMessage = nil
                                fileCheck = nil
                                pickingRelink = true
                            }
                            .disabled(journal == nil || checking || relinking || selected?.canRelink != true)
                        }
                    }
                }
            }
            if relinking { ProgressView("Verifying the selected file…") }
            if checking { ProgressView("Checking recorded files…") }
            if let fileCheck, fileCheck.id == selected?.id { Text(fileCheck.message).foregroundColor(.secondary) }
            if let relinkMessage { Text(relinkMessage).foregroundColor(.secondary) }
            if status != .ready || results.isEmpty { Spacer() }
        }
        .padding(16)
        .task { await refresh() }
        .fileImporter(isPresented: $pickingRelink, allowedContentTypes: [.data]) { result in
            guard let journal, let id = relinkTarget, !relinking else { return }
            relinkTarget = nil
            guard case .success(let selected) = result else { return }
            relinking = true
            Task { @MainActor in
                let scoped = selected.startAccessingSecurityScopedResource()
                defer {
                    if scoped { selected.stopAccessingSecurityScopedResource() }
                    relinking = false
                }
                do {
                    try await journal.relink(id, to: selected)
                    await refresh()
                    relinkMessage = "Existing file verified and linked. The file was not moved or copied."
                } catch {
                    relinkMessage = "The selected file couldn’t be verified and linked. The previous location was kept."
                }
            }
        }
    }

    @MainActor
    private func checkFiles(for id: UUID) async {
        defer { checking = false }
        guard let journal else { return }
        let message: String
        let evidence = (try? await journal.checkCompletedFiles(id)) ?? .unverified
        switch evidence {
        case .verified: message = "The recorded files were verified."
        case .missing: message = "Previously downloaded — file missing."
        case .unavailable: message = "Storage unavailable. Reconnect the drive to check again."
        case .unverified: message = "The recorded files couldn’t be verified."
        }
        fileCheck = FileCheck(id: id, message: message)
    }

    @MainActor
    private func refresh() async {
        status = .loading
        fileCheck = nil
        do {
            let snapshot = try await journal?.recover() ?? []
            try Task.checkCancellation()
            records = snapshot
            status = .ready
        } catch {
            if !Task.isCancelled { status = .failed }
        }
    }
}
