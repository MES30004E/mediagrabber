import SwiftUI

@MainActor
struct BatchRunPanel: View {
    @ObservedObject var run: BatchRun
    let pause: BatchPause?
    let stageFreshReview: (BatchRun.FreshReview) -> Void
    @State private var page = 0
    @State private var filter = BatchRun.Filter.all
    @State private var clearing = false
    @State private var cancelling = false
    @State private var selection = Set<UUID>()
    @State private var cancelledMessage: String?
    @State private var confirmingFreshReview = false
    @State private var freshReview: BatchRun.FreshReview?
    @State private var expanded = true
    #if DEBUG
    @State private var mountedCompleted: Set<UUID> = []
    #endif

    private struct ClearRequest {
        let ids: Set<UUID>
    }

    private struct CancelRequest {
        let ids: Set<UUID>
        let allPages: Bool
    }

    @State private var request: ClearRequest?
    @State private var cancelRequest: CancelRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let pageCount = run.pageCount(in: filter)
            let displayedPage = min(page, max(0, pageCount - 1))
            let rows = run.page(displayedPage, in: filter)
            let visibleIDs = rows.map(\.id)
            let selected = selection.intersection(visibleIDs)
            let selectedWaiting = run.waiting(in: selected)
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
                    HStack {
                        Picker("Status", selection: $filter) {
                            ForEach(BatchRun.Filter.allCases, id: \.self) { scope in
                                Text(scope.rawValue).tag(scope)
                            }
                        }
                        .fixedSize()
                        Text("\(run.count(in: filter)) of \(run.count(in: .all)) items").foregroundColor(.secondary)
                    }
                    .onChange(of: filter) { _ in selection.removeAll(); page = 0 }
                    if rows.isEmpty {
                        Text("No batch items match this status.").foregroundColor(.secondary)
                    } else {
                        if pageCount > 1 {
                            HStack {
                                Button("Previous Page") { selection.removeAll(); page = displayedPage - 1 }.disabled(displayedPage == 0)
                                Text("Page \(displayedPage + 1) of \(pageCount)").foregroundColor(.secondary)
                                Button("Next Page") { selection.removeAll(); page = displayedPage + 1 }.disabled(displayedPage + 1 >= pageCount)
                            }
                        }
                        Table(rows, selection: $selection) {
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
            }
            .onChange(of: visibleIDs) { ids in
                selection.formIntersection(ids)
                page = min(page, max(0, run.pageCount(in: filter) - 1))
            }
            Button("Clear Completed…", action: requestClear)
            .disabled(run.completedCount == 0)
            .help("Clear completed rows across this batch without removing the files or their history.")
            .confirmationDialog("Clear completed batch items?", isPresented: $clearing,
                                titleVisibility: .visible, presenting: request) { target in
                Button("Clear Completed") {
                    confirmClear(target)
                }
                Button("Cancel", role: .cancel) { request = nil }
            } message: { target in
                Text("Remove \(target.ids.count) completed items across this batch? Files and download History will be kept.")
            }
            Menu("Cancel Waiting Items") {
                Button("Selected on This Page…") {
                    let currentPage = min(page, max(0, run.pageCount(in: filter) - 1))
                    let visible = run.visibleSelection(selection, on: currentPage, in: filter)
                    requestCancellation(run.waiting(in: visible), allPages: false)
                }
                .disabled(selectedWaiting.isEmpty)
                Button("All Waiting in This Batch…") {
                    requestCancellation(run.allWaiting, allPages: true)
                }
            }
            .disabled(run.allWaiting.isEmpty)
            .alert("Cancel waiting items?", isPresented: $cancelling, presenting: cancelRequest) { target in
                Button("Cancel Waiting Items", role: .destructive) {
                    let count = run.cancelWaiting(target.ids, resuming: pause)
                    cancelledMessage = count > 0 ? "Cancelled \(count) waiting items." : "No selected items were still waiting."
                    cancelRequest = nil
                }
                Button("Keep Items", role: .cancel) { cancelRequest = nil }
            } message: { target in
                let scope = target.allPages ? "waiting items across this batch" : "selected items on this page"
                Text("Cancel up to \(target.ids.count) \(scope)? Items that have started checking or downloading will keep running.")
            }
            if run.freshReview(for: selected) != nil {
                Button("Review Selected Unfinished Items…") {
                    let currentPage = min(page, max(0, run.pageCount(in: filter) - 1))
                    let visible = run.visibleSelection(selection, on: currentPage, in: filter)
                    guard let current = run.freshReview(for: visible) else { return }
                    freshReview = current
                    confirmingFreshReview = true
                }
                .alert("Review unfinished items?", isPresented: $confirmingFreshReview, presenting: freshReview) { target in
                    if !target.links.isEmpty {
                        Button("Replace Download Input") { stageFreshReview(target); freshReview = nil }
                    }
                    Button(target.links.isEmpty ? "OK" : "Cancel", role: .cancel) { freshReview = nil }
                } message: { target in
                    if target.links.isEmpty {
                        Text("No links could be rebuilt. Paste the original links in Download to review these items.")
                    } else {
                        Text("\(target.links.count) links will replace the current Download input and any staged groups. Choose Authentication again if needed. Nothing starts until you choose Analyse. Repeated links omitted: \(target.duplicateLinkCount). Original link required: \(target.missingLinkCount).")
                    }
                }
            }
            #if DEBUG
            .task(id: mountedCompleted) { @MainActor in
                // Test the mounted controls' handlers without requiring
                // Accessibility permission or pretending to click a dialog.
                let ids = mountedCompleted
                guard NativeWindowSmoke.checkingBatchClear, ids.count == 2, ids == run.completedIDs else { return }
                guard await NativeWindowSmoke.waitForBatchCaptures(), !Task.isCancelled, ids == run.completedIDs else { return }
                requestClear()
                guard clearing, let target = request, target.ids == ids else { return }
                clearing = false
                confirmClear(target)
            }
            #endif
            if let cancelledMessage { Text(cancelledMessage).font(.callout).foregroundColor(.secondary) }
        }
    }

    private func requestClear() {
        guard run.completedCount > 0 else { return }
        request = ClearRequest(ids: run.completedIDs)
        clearing = true
    }

    private func requestCancellation(_ ids: Set<UUID>, allPages: Bool) {
        guard !ids.isEmpty else { return }
        cancelRequest = CancelRequest(ids: ids, allPages: allPages)
        cancelling = true
    }

    private func confirmClear(_ target: ClearRequest) {
        run.clearCompleted(target.ids)
        selection.subtract(target.ids)
        page = min(page, max(0, run.pageCount(in: filter) - 1))
        request = nil
    }
}
