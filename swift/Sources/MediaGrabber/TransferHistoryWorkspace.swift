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

    private enum Status { case loading, ready, failed }

    var body: some View {
        let results = TransferJournal.Record.matching(records, query: query)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("History").font(.title2.bold())
                Spacer()
                Button("Refresh") { Task { await refresh() } }
                    .disabled(status == .loading || journal == nil || relinking)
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
                    TextField("Search History", text: $query)
                        .accessibilityLabel("Search History")
                    if results.isEmpty {
                        Text("No transfer records match your search.")
                            .foregroundColor(.secondary)
                    } else {
                        Table(results, selection: $selection) {
                            TableColumn("Status", value: \.statusLabel)
                            TableColumn("Started") { Text($0.started, style: .date) }
                            TableColumn("Output", value: \.outputLabel)
                        }
                        Button("Locate Existing File…") {
                            relinkTarget = selection
                            relinkMessage = nil
                            pickingRelink = true
                        }
                        .disabled(journal == nil || relinking || !results.contains(where: {
                            $0.id == selection && $0.canRelink
                        }))
                    }
                }
            }
            if relinking { ProgressView("Verifying the selected file…") }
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
    private func refresh() async {
        status = .loading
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
