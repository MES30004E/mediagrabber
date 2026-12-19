import Foundation

/// Add a reference on explicit request; never copy or move the converted file.
@MainActor
enum ConversionLibraryImport {
    enum Result: Equatable { case added, alreadyListed, unavailable, saveFailed }

    static func run(_ output: URL, to library: LibraryStore) -> Result {
        guard LocalMediaCatalog.kind(of: output) == .video,
              (try? LocalPlayback.checkReadableFile(at: output)) != nil else { return .unavailable }
        if library.catalog.entries.contains(where: { $0.url.standardizedFileURL == output.standardizedFileURL }) {
            return .alreadyListed
        }
        if !library.add([output]).isEmpty { return .added }
        return .saveFailed
    }
}
