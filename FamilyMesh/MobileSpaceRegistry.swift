import Foundation

enum MobileSpaceThreatMode: String, Codable, Equatable {
    case housecat
    case indoorOutdoor
    case feral
}

extension MobileSpaceThreatMode {
    init(_ mode: ThreatMode) {
        switch mode {
        case .housecat:
            self = .housecat
        case .indoorOutdoor:
            self = .indoorOutdoor
        case .feral:
            self = .feral
        }
    }
}

struct MobileSpaceBootRecord: Codable, Equatable, Identifiable {
    let id: String
    var isActive: Bool
    var storageRoot: String
    var lastUsedAtMs: Int64
    var threatMode: MobileSpaceThreatMode
    var pendingPushHint: Bool
}

struct MobileSpaceLogoMetadata: Codable, Equatable {
    enum Kind: String, Codable {
        case builtInDefault
        case custom
    }

    var sourceRelayURL: String
    var fetchedAtMs: Int64
    var contentHashHex: String
    var kind: Kind
}

struct MobileSpacePushRegistrationState: Codable, Equatable {
    var lastToken: String?
    var lastSuccessAtMs: Int64
    var lastFailureAtMs: Int64
    var retryAfterMs: Int64

    static let empty = MobileSpacePushRegistrationState(
        lastToken: nil,
        lastSuccessAtMs: 0,
        lastFailureAtMs: 0,
        retryAfterMs: 0
    )
}

struct MobileSpaceMetadata: Codable, Equatable {
    var identityFingerprint: String
    var canonicalRelayMeshId: String
    var displayName: String
    var primaryRelayURL: String
    var relayURLs: [String]
    var logoCacheKey: String?
    var logoCacheMetadata: MobileSpaceLogoMetadata?
    var createdAtMs: Int64
    var isSignedIn: Bool
    var pushRegistrationState: MobileSpacePushRegistrationState
}

enum MobileSpaceRegistryError: Error, Equatable {
    case lockedFeralLegacy
    case missingSpace
}

actor MobileSpaceRegistry {
    static let registryFilename = "mobile-spaces-registry.json"
    static let metadataFilename = "space-metadata.json"
    static let spacesDirectoryName = "spaces"
    static let legacySpaceId = "legacy"

    private let rootDir: URL
    private let registryURL: URL
    private let nowMs: () -> Int64

    init(rootDir: URL = AppPaths.supportDirectory, nowMs: @escaping () -> Int64 = {
        Int64(Date().timeIntervalSince1970 * 1000)
    }) {
        self.rootDir = rootDir
        self.registryURL = rootDir.appendingPathComponent(Self.registryFilename, isDirectory: false)
        self.nowMs = nowMs
        try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
    }

    func loadBootRecords() -> [MobileSpaceBootRecord] {
        guard let data = try? Data(contentsOf: registryURL),
              let decoded = try? JSONDecoder().decode([MobileSpaceBootRecord].self, from: data)
        else { return [] }
        return decoded
    }

    func saveBootRecords(_ records: [MobileSpaceBootRecord]) throws {
        let data = try JSONEncoder().encode(records)
        try data.write(to: registryURL, options: [.atomic])
    }

    func bootstrapLegacyIfNeeded(threatMode: MobileSpaceThreatMode) throws -> MobileSpaceBootRecord? {
        if !loadBootRecords().isEmpty { return nil }
        guard threatMode != .feral else { throw MobileSpaceRegistryError.lockedFeralLegacy }
        let record = MobileSpaceBootRecord(
            id: Self.legacySpaceId,
            isActive: true,
            storageRoot: rootDir.path,
            lastUsedAtMs: nowMs(),
            threatMode: threatMode,
            pendingPushHint: false
        )
        try saveBootRecords([record])
        return record
    }

    func activeBootRecord() -> MobileSpaceBootRecord? {
        loadBootRecords().first(where: { $0.isActive }) ?? loadBootRecords().first
    }

    func spaceRoot(for id: String) -> URL {
        if id == Self.legacySpaceId { return rootDir }
        let dir = rootDir
            .appendingPathComponent(Self.spacesDirectoryName, isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func metadata(for id: String) -> MobileSpaceMetadata? {
        let url = spaceRoot(for: id).appendingPathComponent(Self.metadataFilename, isDirectory: false)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(MobileSpaceMetadata.self, from: data)
        else { return nil }
        return decoded
    }

    func saveMetadata(_ metadata: MobileSpaceMetadata, for id: String) throws {
        let url = spaceRoot(for: id).appendingPathComponent(Self.metadataFilename, isDirectory: false)
        let data = try JSONEncoder().encode(metadata)
        try data.write(to: url, options: [.atomic])
    }

    func switchActiveSpace(to id: String) throws {
        var records = loadBootRecords()
        guard records.contains(where: { $0.id == id }) else { throw MobileSpaceRegistryError.missingSpace }
        let stamp = nowMs()
        for index in records.indices {
            records[index].isActive = records[index].id == id
            if records[index].id == id {
                records[index].lastUsedAtMs = stamp
            }
        }
        try saveBootRecords(records)
    }

    func addOrUpdateValidatedSpace(
        id: String = UUID().uuidString,
        threatMode: MobileSpaceThreatMode,
        metadata incoming: MobileSpaceMetadata
    ) throws -> MobileSpaceBootRecord {
        var records = loadBootRecords()
        for record in records {
            if let existing = metadata(for: record.id),
               existing.identityFingerprint == incoming.identityFingerprint,
               existing.canonicalRelayMeshId == incoming.canonicalRelayMeshId {
                try saveMetadata(incoming, for: record.id)
                try switchActiveSpace(to: record.id)
                return activeBootRecord()!
            }
        }

        let root = spaceRoot(for: id)
        let record = MobileSpaceBootRecord(
            id: id,
            isActive: true,
            storageRoot: root.path,
            lastUsedAtMs: nowMs(),
            threatMode: threatMode,
            pendingPushHint: false
        )
        for index in records.indices { records[index].isActive = false }
        records.append(record)
        try saveMetadata(incoming, for: id)
        try saveBootRecords(records)
        return record
    }

    func markPendingPushForLockedFeralSpace(id: String) throws {
        var records = loadBootRecords()
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            throw MobileSpaceRegistryError.missingSpace
        }
        records[index].pendingPushHint = true
        try saveBootRecords(records)
    }

    func syncCandidatesForPushWake(limitInactive: Int = 5) -> [MobileSpaceBootRecord] {
        let records = loadBootRecords()
        let active = records.filter { $0.isActive && $0.threatMode != .feral }
        let inactive = records
            .filter { !$0.isActive && $0.threatMode != .feral }
            .sorted { $0.lastUsedAtMs > $1.lastUsedAtMs }
            .prefix(limitInactive)
        return active + inactive
    }

    func legacyResetAllowlist() -> [URL] {
        [
            "state.json",
            "state.json.tmp",
            "chat.sqlite3",
            "chat.sqlite3-wal",
            "chat.sqlite3-shm",
            "chat.sqlite3.transition.tmp",
            "chat.sqlite3.transition.tmp-wal",
            "chat.sqlite3.transition.tmp-shm",
            "identity-secrets.fmenc",
            "identity-secrets.fmenc.tmp",
            "local-account-secrets.fmenc",
            "local-account-secrets.fmenc.tmp",
        ].map { rootDir.appendingPathComponent($0, isDirectory: false) }
    }
}

struct MobileSpaceContext: Equatable {
    let spaceId: String
    let identityFingerprint: String
    let authToken: String
    let relayURLs: [String]
    let storageRoot: URL

    func acceptsResult(for resultSpaceId: String) -> Bool {
        resultSpaceId == spaceId
    }
}
