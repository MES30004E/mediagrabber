import Foundation

@MainActor
enum HistoryLibraryImport {
    enum Result: Equatable {
        case unavailable(TransferDestination.ArchiveEvidence)
        case noMedia
        case saveFailed
        case added([URL])
    }

    static func run(
        _ id: UUID, journal: TransferJournal, library: LibraryStore
    ) async throws -> Result {
        let checked = try await journal.checkedCompletedFiles(id)
        return try addVerified(checked, to: library)
    }

    static func addVerified(_ checked: TransferJournal.CheckedFiles, to library: LibraryStore) throws -> Result {
        try Task.checkCancellation()
        guard checked.status == .verified else { return .unavailable(checked.status) }
        let media = checked.verifiedURLs.filter {
            let kind = LocalMediaCatalog.kind(of: $0)
            return kind == .audio || kind == .video
        }
        guard !media.isEmpty else { return .noMedia }
        let references = library.add(media)
        return references.isEmpty ? .saveFailed : .added(references)
    }
}
