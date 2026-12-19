import SwiftUI

struct TransferHistoryWorkspace: View {
    let journal: TransferJournal?
    @State private var records: [TransferJournal.Record] = []
    @State private var query = ""
    @State private var status = Status.loading

    private enum Status { case loading, ready, failed }

    var body: some View {
        let results = TransferJournal.Record.matching(records, query: query)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("History").font(.title2.bold())
                Spacer()
                Button("Refresh") { Task { await refresh() } }
                    .disabled(status == .loading || journal == nil)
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
                        Table(results) {
                            TableColumn("Status", value: \.statusLabel)
                            TableColumn("Started") { Text($0.started, style: .date) }
                            TableColumn("Output", value: \.outputLabel)
                        }
                    }
                }
            }
            if status != .ready || results.isEmpty { Spacer() }
        }
        .padding(16)
        .task { await refresh() }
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
