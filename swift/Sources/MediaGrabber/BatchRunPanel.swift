import SwiftUI

@MainActor
struct BatchRunPanel: View {
    @ObservedObject var run: BatchRun
    @State private var page = 0
    @State private var clearing = false
    @State private var expanded = true
    #if DEBUG
    @State private var mountedCompleted: Set<UUID> = []
    #endif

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
                        #if DEBUG
                        .onAppear {
                            if mountedCompleted.count == 2 && run.completedCount == 0 {
                                NativeWindowSmoke.recordBatchClear()
                            }
                        }
                        #endif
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
                        TableColumn("Status") { row in
                            Text(row.status.rawValue)
                                #if DEBUG
                                .task(id: row.status) { @MainActor in
                                    if NativeWindowSmoke.checkingBatchClear && row.status.isCompleted {
                                        mountedCompleted.insert(row.id)
                                    }
                                }
                                #endif
                        }
                    }
                    .frame(minHeight: 140, idealHeight: 210, maxHeight: 240)
                    .accessibilityIdentifier("batch-run-items")
                }
            }
            Button("Clear Completed…", action: requestClear)
            .disabled(run.completedCount == 0)
            .help("Clear completed rows from this list without removing the files or their history.")
            .confirmationDialog("Clear completed batch items?", isPresented: $clearing,
                                titleVisibility: .visible, presenting: request) { target in
                Button("Clear Completed") {
                    confirmClear(target)
                }
                Button("Cancel", role: .cancel) { request = nil }
            } message: { target in
                Text("Remove \(target.ids.count) completed items from this list? Files and download History will be kept.")
            }
            #if DEBUG
            .onChange(of: mountedCompleted) { ids in
                // Test the mounted controls' handlers without requiring
                // Accessibility permission or pretending to click a dialog.
                guard NativeWindowSmoke.checkingBatchClear, ids.count == 2, ids == run.completedIDs else { return }
                requestClear()
                guard clearing, let target = request, target.ids == ids else { return }
                clearing = false
                confirmClear(target)
            }
            #endif
        }
    }

    private func requestClear() {
        guard run.completedCount > 0 else { return }
        request = ClearRequest(ids: run.completedIDs)
        clearing = true
    }

    private func confirmClear(_ target: ClearRequest) {
        run.clearCompleted(target.ids)
        page = min(page, max(0, run.pageCount - 1))
        request = nil
    }
}
