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
        return try await addVerified(checked, to: library)
    }

    static func addVerified(_ checked: TransferJournal.CheckedFiles, to library: LibraryStore) async throws -> Result {
        try Task.checkCancellation()
        guard checked.status == .verified else { return .unavailable(checked.status) }
        let media = checked.verifiedURLs.filter {
            let kind = LocalMediaCatalog.kind(of: $0)
            return kind == .audio || kind == .video
        }
        guard !media.isEmpty else { return .noMedia }
        let imported = await library.importSelected(media)
        let references = imported?.accepted ?? []
        return references.isEmpty ? .saveFailed : .added(references)
    }
}
