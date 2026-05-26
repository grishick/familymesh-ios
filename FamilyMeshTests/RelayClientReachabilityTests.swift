import XCTest

final class RelayClientReachabilityTests: XCTestCase {
    func testLiveKitProbeRequestUsesRtcEndpointAndBearerToken() throws {
        let request = try XCTUnwrap(LiveKitReachability.probeRequest(
            livekitUrl: "wss://livekit.example.test/",
            participantToken: "participant token/with spaces"
        ))
        let url = try XCTUnwrap(request.url)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))

        XCTAssertEqual(components.scheme, "wss")
        XCTAssertEqual(components.path, "/rtc")
        XCTAssertNil(components.queryItems?.first(where: { $0.name == "access_token" })?.value)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer participant token/with spaces")
        XCTAssertEqual(components.queryItems?.first(where: { $0.name == "auto_subscribe" })?.value, "1")
        XCTAssertEqual(components.queryItems?.first(where: { $0.name == "sdk" })?.value, "familymesh-ios-probe")
        XCTAssertEqual(components.queryItems?.first(where: { $0.name == "protocol" })?.value, "16")
    }

    func testLiveKitProbeURLAppendsRtcBelowExplicitBasePathAndRejectsHttp() throws {
        let url = try XCTUnwrap(LiveKitReachability.probeURL(livekitUrl: "ws://livekit.example.test/custom", participantToken: "t"))
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.path, "/custom/rtc")
        let rtcUrl = try XCTUnwrap(LiveKitReachability.probeURL(livekitUrl: "ws://livekit.example.test/rtc", participantToken: "t"))
        XCTAssertEqual(URLComponents(url: rtcUrl, resolvingAgainstBaseURL: false)?.path, "/rtc")
        XCTAssertNil(LiveKitReachability.probeURL(livekitUrl: "https://livekit.example.test", participantToken: "t"))
    }

    func testReachabilityTelemetryCanBeForcedByManualRelayTest() {
        let last: TimeInterval = 1_000
        XCTAssertFalse(LiveKitReachability.shouldSubmitTelemetry(now: last + 10, lastSubmittedAt: last, minInterval: 300))
        XCTAssertTrue(LiveKitReachability.shouldSubmitTelemetry(now: last + 10, lastSubmittedAt: last, minInterval: 300, force: true))
    }
}
