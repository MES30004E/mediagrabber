/// An in-memory suggestion, not a persisted request or authority to replay.
struct FreshReviewInput: Equatable, Sendable {
    var links: [String]
    var missingLinkCount = 0
    var duplicateLinkCount = 0
}
