import Foundation

/// Add a reference on explicit request; never copy or move the converted file.
@MainActor
enum ConversionLibraryImport {
    enum Result: Equatable { case added, alreadyListed, unavailable, saveFailed }

    static func run(_ output: URL, to library: LibraryStore) async -> Result {
        guard LocalMediaCatalog.kind(of: output) == .video,
              (try? await LocalPlayback.referenceAvailability(at: output)) == .readable else { return .unavailable }
        // Use the result under the catalog lock, rather than the window’s
        // cached snapshot: another instance may already have added the copy.
        guard let result = await library.importSelected([output]), !result.accepted.isEmpty else { return .saveFailed }
        return result.added > 0 ? .added : .alreadyListed
    }
}
