import AppKit
import QuickLookThumbnailing
import SwiftUI

/// A single selected-file preview. No filesystem scan, network URL, disk cache,
/// or background work for unselected rows.
struct LibraryThumbnail: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "film").foregroundColor(.secondary)
            }
        }
        .frame(width: 72, height: 48)
        .accessibilityHidden(true)
        .task { await load() }
    }

    @MainActor
    private func load() async {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let generator = QLThumbnailGenerator.shared
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: 144, height: 96), scale: 1, representationTypes: .thumbnail
        )
        do {
            let representation = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await generator.generateBestRepresentation(for: request)
            } onCancel: {
                generator.cancel(request)
            }
            try Task.checkCancellation()
            image = representation.nsImage
        } catch {
            // Missing/unsupported images keep the neutral placeholder.
        }
    }
}
