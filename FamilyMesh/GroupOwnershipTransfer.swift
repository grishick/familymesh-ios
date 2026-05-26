import Foundation

func groupOwnershipTransferCandidates(
    members: [String],
    selfFingerprint: String,
    displayName: (String) -> String
) -> [String] {
    Array(Set(members))
        .filter { !$0.isEmpty && $0 != selfFingerprint }
        .sorted { a, b in displayName(a).localizedCaseInsensitiveCompare(displayName(b)) == .orderedAscending }
}
