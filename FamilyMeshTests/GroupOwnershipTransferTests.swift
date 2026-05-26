import XCTest

final class GroupOwnershipTransferTests: XCTestCase {
    func testTransferCandidatesExcludeSelfEmptyFingerprintsAndSortByDisplayName() {
        let names = [
            "self": "Me",
            "zed": "Zed",
            "amy": "Amy",
            "bob": "Bob",
        ]

        let candidates = groupOwnershipTransferCandidates(
            members: ["zed", "", "self", "amy", "zed", "bob"],
            selfFingerprint: "self",
            displayName: { names[$0] ?? $0 }
        )

        XCTAssertEqual(candidates, ["amy", "bob", "zed"])
    }
}
