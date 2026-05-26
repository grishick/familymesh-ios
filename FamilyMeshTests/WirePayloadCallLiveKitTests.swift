import XCTest

final class WirePayloadCallLiveKitTests: XCTestCase {
    private let mediaKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

    func testReadReceiptAcceptsReaderLocalDmThreadIdOnRecipientSide() throws {
        XCTAssertTrue(readReceiptAppliesToLocalThread(
            receiptChannelId: "dm:alice",
            localThreadId: "dm:bob",
            selfFingerprint: "alice"
        ))
        XCTAssertTrue(readReceiptAppliesToLocalThread(
            receiptChannelId: "dm:bob",
            localThreadId: "dm:bob",
            selfFingerprint: "alice"
        ))
        XCTAssertFalse(readReceiptAppliesToLocalThread(
            receiptChannelId: "dm:charlie",
            localThreadId: "dm:bob",
            selfFingerprint: "alice"
        ))
        XCTAssertFalse(readReceiptAppliesToLocalThread(
            receiptChannelId: "group-1",
            localThreadId: "group-1",
            selfFingerprint: "alice"
        ))
    }

    func testCallPayloadRoundTripsLiveKitCandidatesAndSelection() throws {
        let candidates = [
            WireLiveKitCandidate(
                relayId: "speakez",
                relayUrl: "https://speakez-rl.katzenchat.com",
                livekitUrl: "wss://speakez-lkt.katzenchat.com",
                latencyBucketMs: "100-250"
            ),
            WireLiveKitCandidate(
                relayId: "euw2",
                relayUrl: "https://euw2-rl.katzenchat.com",
                livekitUrl: "wss://euw2-lkt.katzenchat.com",
                latencyBucketMs: nil
            ),
        ]

        let invite = decodeWirePayload(try encodeCallPayload(
            op: "invite",
            callId: "call-1",
            channelId: "dm:peer",
            media: "video",
            mediaKey: mediaKey,
            livekitCandidates: candidates
        ))
        XCTAssertEqual(invite.call?.livekitCandidates.count, 2)
        XCTAssertEqual(invite.call?.livekitCandidates.first?.relayId, "speakez")
        XCTAssertEqual(invite.call?.livekitCandidates.first?.latencyBucketMs, "100-250")
        XCTAssertEqual(invite.call?.mediaKey, mediaKey)

        let accept = decodeWirePayload(try encodeCallPayload(
            op: "accept",
            callId: "call-1",
            channelId: "dm:peer",
            media: nil,
            selectedLiveKit: candidates[1]
        ))
        XCTAssertEqual(accept.call?.selectedLiveKit?.relayId, "euw2")
        XCTAssertEqual(accept.call?.selectedLiveKit?.livekitUrl, "wss://euw2-lkt.katzenchat.com")
    }

    func testCallPayloadRoundTripsGroupLeaveSignal() throws {
        let leave = decodeWirePayload(try encodeCallPayload(
            op: "leave",
            callId: "call-1",
            channelId: "group-1",
            media: nil
        ))

        XCTAssertEqual(leave.call?.op, "leave")
        XCTAssertEqual(leave.call?.channelId, "group-1")
    }

    func testCallInviteRequiresValidInviteOnlyMediaKey() throws {
        XCTAssertThrowsError(try encodeCallPayload(
            op: "invite",
            callId: "call-1",
            channelId: "dm:peer",
            media: "video"
        ))
        XCTAssertThrowsError(try encodeCallPayload(
            op: "accept",
            callId: "call-1",
            channelId: "dm:peer",
            media: nil,
            mediaKey: mediaKey
        ))
        XCTAssertNil(decodeWirePayload(Data("""
        {"v":1,"t":"call","op":"invite","cid":"call-1","ch":"dm:peer","media":"video","mk":"short"}
        """.utf8)).call)
        let legacyInvite = decodeWirePayload(Data("""
        {"v":1,"t":"call","op":"invite","cid":"legacy-call","ch":"dm:peer","media":"audio"}
        """.utf8))
        XCTAssertEqual(legacyInvite.call?.callId, "legacy-call")
        XCTAssertNil(legacyInvite.call?.mediaKey)
        XCTAssertNil(decodeWirePayload(Data("""
        {"v":1,"t":"call","op":"accept","cid":"call-1","ch":"dm:peer","mk":"\(mediaKey)"}
        """.utf8)).call)
    }
}
