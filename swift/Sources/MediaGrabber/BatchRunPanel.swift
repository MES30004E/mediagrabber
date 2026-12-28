import SwiftUI

@MainActor
struct BatchRunPanel: View {
    @ObservedObject var run: BatchRun
    @State private var page = 0
    @State private var clearing = false
    @State private var expanded = true

    private struct ClearRequest {
        let ids: Set<UUID>
    }

    @State private var request: ClearRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let displayedPage = min(page, max(0, run.pageCount - 1))
            DisclosureGroup("Batch Items", isExpanded: $expanded) {
                if run.pageCount == 0 {
                    Text("No items to show. Download records are still in History.")
                        .foregroundColor(.secondary)
                } else {
                    if run.pageCount > 1 {
                        HStack {
                            Button("Previous Page") { page = displayedPage - 1 }.disabled(displayedPage == 0)
                            Text("Page \(displayedPage + 1) of \(run.pageCount)").foregroundColor(.secondary)
                            Button("Next Page") { page = displayedPage + 1 }.disabled(displayedPage + 1 >= run.pageCount)
                        }
                    }
                    Table(run.page(displayedPage)) {
                        TableColumn("Item", value: \.title)
                        TableColumn("Status") { row in Text(row.status.rawValue) }
                    }
                    .frame(minHeight: 140, idealHeight: 210, maxHeight: 240)
                    .accessibilityIdentifier("batch-run-items")
                }
            }
            Button("Clear Completed…") {
                request = ClearRequest(ids: run.completedIDs)
                clearing = true
            }
            .disabled(run.completedCount == 0)
            .help("Clear completed rows from this list without removing the files or their history.")
            .confirmationDialog("Clear completed batch items?", isPresented: $clearing,
                                titleVisibility: .visible, presenting: request) { target in
                Button("Clear Completed") {
                    run.clearCompleted(target.ids)
                    page = min(page, max(0, run.pageCount - 1))
                    request = nil
                }
                Button("Cancel", role: .cancel) { request = nil }
            } message: { target in
                Text("Remove \(target.ids.count) completed items from this list? Files and download History will be kept.")
            }
        }
    }
}
