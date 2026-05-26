import XCTest

final class MobileSpaceRegistryTests: XCTestCase {
    func testBootRegistryDoesNotPersistSensitiveMetadata() async throws {
        let dir = try tempDir()
        let registry = MobileSpaceRegistry(rootDir: dir, nowMs: { 1234 })

        _ = try await registry.addOrUpdateValidatedSpace(
            id: "space-a",
            threatMode: .indoorOutdoor,
            metadata: metadata()
        )

        let registryText = try String(contentsOf: dir.appendingPathComponent(MobileSpaceRegistry.registryFilename))
        XCTAssertTrue(registryText.contains("space-a"))
        XCTAssertFalse(registryText.contains("fingerprint-a"))
        XCTAssertFalse(registryText.contains("https://relay.example"))
        XCTAssertFalse(registryText.contains("Family Space"))
        XCTAssertFalse(registryText.contains("logo-a"))

        let loaded = await registry.metadata(for: "space-a")
        XCTAssertEqual(loaded?.identityFingerprint, "fingerprint-a")
        XCTAssertEqual(loaded?.canonicalRelayMeshId, "mesh-a")
    }

    func testDuplicateDetectionUsesFingerprintAndCanonicalRelayMeshId() async throws {
        let registry = MobileSpaceRegistry(rootDir: try tempDir(), nowMs: { 100 })

        _ = try await registry.addOrUpdateValidatedSpace(id: "space-a", threatMode: .housecat, metadata: metadata())
        _ = try await registry.addOrUpdateValidatedSpace(
            id: "space-b",
            threatMode: .housecat,
            metadata: metadata(displayName: "Updated")
        )
        _ = try await registry.addOrUpdateValidatedSpace(
            id: "space-c",
            threatMode: .housecat,
            metadata: metadata(canonicalRelayMeshId: "mesh-b")
        )

        let records = await registry.loadBootRecords()
        XCTAssertEqual(records.map(\.id), ["space-a", "space-c"])
        let spaceA = await registry.metadata(for: "space-a")
        let spaceC = await registry.metadata(for: "space-c")
        XCTAssertEqual(spaceA?.displayName, "Updated")
        XCTAssertEqual(spaceC?.canonicalRelayMeshId, "mesh-b")
    }

    func testLockedFeralLegacyDoesNotCreatePartialRegistry() async throws {
        let dir = try tempDir()
        let registry = MobileSpaceRegistry(rootDir: dir)

        do {
            _ = try await registry.bootstrapLegacyIfNeeded(threatMode: .feral)
            XCTFail("Expected locked Feral legacy migration to throw")
        } catch MobileSpaceRegistryError.lockedFeralLegacy {
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(MobileSpaceRegistry.registryFilename).path))
            let records = await registry.loadBootRecords()
            XCTAssertTrue(records.isEmpty)
        }
    }

    func testPushWakeSkipsFeralSpacesAndCapsInactiveSpaces() async throws {
        let registry = MobileSpaceRegistry(rootDir: try tempDir())
        try await registry.saveBootRecords([
            MobileSpaceBootRecord(id: "active", isActive: true, storageRoot: "/active", lastUsedAtMs: 10, threatMode: .housecat, pendingPushHint: false),
            MobileSpaceBootRecord(id: "feral", isActive: false, storageRoot: "/feral", lastUsedAtMs: 99, threatMode: .feral, pendingPushHint: false),
            MobileSpaceBootRecord(id: "one", isActive: false, storageRoot: "/one", lastUsedAtMs: 30, threatMode: .housecat, pendingPushHint: false),
            MobileSpaceBootRecord(id: "two", isActive: false, storageRoot: "/two", lastUsedAtMs: 20, threatMode: .indoorOutdoor, pendingPushHint: false),
        ])

        let candidates = await registry.syncCandidatesForPushWake(limitInactive: 1)
        XCTAssertEqual(candidates.map(\.id), ["active", "one"])

        try await registry.markPendingPushForLockedFeralSpace(id: "feral")
        let records = await registry.loadBootRecords()
        XCTAssertTrue(records.first { $0.id == "feral" }?.pendingPushHint == true)
    }

    func testSpaceContextRejectsLateResultsFromOtherSpaces() {
        let context = MobileSpaceContext(
            spaceId: "space-a",
            identityFingerprint: "fp",
            authToken: "token",
            relayURLs: ["https://relay.example"],
            storageRoot: URL(fileURLWithPath: "/tmp/space-a")
        )
        XCTAssertTrue(context.acceptsResult(for: "space-a"))
        XCTAssertFalse(context.acceptsResult(for: "space-b"))
    }

    func testLegacyResetAllowlistDoesNotIncludeSpacesDirectoryOrRegistry() async throws {
        let registry = MobileSpaceRegistry(rootDir: try tempDir())
        let names = await registry.legacyResetAllowlist().map(\.lastPathComponent)
        XCTAssertTrue(names.contains("chat.sqlite3"))
        XCTAssertTrue(names.contains("state.json"))
        XCTAssertFalse(names.contains(MobileSpaceRegistry.spacesDirectoryName))
        XCTAssertFalse(names.contains(MobileSpaceRegistry.registryFilename))
    }

    private func metadata(
        identityFingerprint: String = "fingerprint-a",
        canonicalRelayMeshId: String = "mesh-a",
        displayName: String = "Family Space"
    ) -> MobileSpaceMetadata {
        MobileSpaceMetadata(
            identityFingerprint: identityFingerprint,
            canonicalRelayMeshId: canonicalRelayMeshId,
            displayName: displayName,
            primaryRelayURL: "https://relay.example",
            relayURLs: ["https://relay.example", "https://relay-two.example"],
            logoCacheKey: "logo-a",
            logoCacheMetadata: nil,
            createdAtMs: 1,
            isSignedIn: true,
            pushRegistrationState: .empty
        )
    }

    private func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mobile-space-registry-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
