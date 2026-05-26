import Foundation

struct BurashkaInvite {
    let inviteSecretBase64: String
    let relayHosts: [String] // host or host:port
}

enum BurashkaInviteError: LocalizedError {
    case unsupportedVersion
    case malformed
    case missingRelays
    case tooManyRelays

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion: return "Unsupported invite format."
        case .malformed: return "Malformed invite payload."
        case .missingRelays: return "Invite is missing relay hosts."
        case .tooManyRelays: return "Invite includes too many relays (max 5)."
        }
    }
}

enum BurashkaInviteCodec {
    static func parseFM1(_ text: String) throws -> BurashkaInvite {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("FM1.") else { throw BurashkaInviteError.unsupportedVersion }
        let b64url = String(t.dropFirst(4))
        guard let raw = Data(base64URLEncoded: b64url) else { throw BurashkaInviteError.malformed }
        let cbor = try CborLite.decode(raw)

        guard case let .map(m) = cbor else { throw BurashkaInviteError.malformed }
        guard case let .bytes(secretBytes)? = m[.uint(2)] else { throw BurashkaInviteError.malformed }
        guard case let .array(arr)? = m[.uint(3)] else { throw BurashkaInviteError.malformed }

        let secretB64 = secretBytes.base64EncodedString()
        var hosts: [String] = []
        var seen = Set<String>()
        for v in arr {
            guard case let .text(s) = v else { continue }
            let h = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if h.isEmpty { continue }
            let k = h.lowercased()
            if seen.contains(k) { continue }
            seen.insert(k)
            hosts.append(h)
        }
        if hosts.isEmpty { throw BurashkaInviteError.missingRelays }
        if hosts.count > 5 { throw BurashkaInviteError.tooManyRelays }
        return BurashkaInvite(inviteSecretBase64: secretB64, relayHosts: hosts)
    }
}

// MARK: - Base64url helper

private extension Data {
    init?(base64URLEncoded: String) {
        var s = base64URLEncoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let pad = (4 - (s.count % 4)) % 4
        if pad > 0 { s += String(repeating: "=", count: pad) }
        guard let d = Data(base64Encoded: s) else { return nil }
        self = d
    }
}

// MARK: - Minimal CBOR decoder for FM1

private enum CborLite {
    enum Value: Hashable {
        case uint(UInt64)
        case bytes(Data)
        case text(String)
        case array([Value])
        case map([Value: Value])
    }

    static func decode(_ data: Data) throws -> Value {
        var r = Reader(data)
        let v = try r.readValue()
        guard r.idx == data.count else { throw BurashkaInviteError.malformed }
        return v
    }

    private struct Reader {
        let data: Data
        var idx: Int = 0

        init(_ data: Data) { self.data = data }

        mutating func readByte() throws -> UInt8 {
            guard idx < data.count else { throw BurashkaInviteError.malformed }
            let b = data[idx]
            idx += 1
            return b
        }

        mutating func readN(_ n: Int) throws -> Data {
            guard idx + n <= data.count else { throw BurashkaInviteError.malformed }
            let sub = data[idx ..< idx + n]
            idx += n
            return sub
        }

        mutating func readUInt(_ ai: UInt8) throws -> UInt64 {
            switch ai {
            case 0 ... 23:
                return UInt64(ai)
            case 24:
                return UInt64(try readByte())
            case 25:
                let d = try readN(2)
                return (UInt64(d[d.startIndex]) << 8) | UInt64(d[d.startIndex + 1])
            case 26:
                let d = try readN(4)
                var v: UInt64 = 0
                for b in d { v = (v << 8) | UInt64(b) }
                return v
            case 27:
                let d = try readN(8)
                var v: UInt64 = 0
                for b in d { v = (v << 8) | UInt64(b) }
                return v
            default:
                throw BurashkaInviteError.malformed
            }
        }

        mutating func readValue() throws -> Value {
            let ib = try readByte()
            let major = ib >> 5
            let ai = ib & 0x1f
            if ai == 31 { throw BurashkaInviteError.malformed } // indefinite not supported

            switch major {
            case 0: // uint
                return .uint(try readUInt(ai))
            case 2: // bytes
                let n = Int(try readUInt(ai))
                return .bytes(try readN(n))
            case 3: // text
                let n = Int(try readUInt(ai))
                let d = try readN(n)
                guard let s = String(data: d, encoding: .utf8) else { throw BurashkaInviteError.malformed }
                return .text(s)
            case 4: // array
                let n = Int(try readUInt(ai))
                var out: [Value] = []
                out.reserveCapacity(n)
                for _ in 0 ..< n { out.append(try readValue()) }
                return .array(out)
            case 5: // map
                let n = Int(try readUInt(ai))
                var out: [Value: Value] = [:]
                out.reserveCapacity(n)
                for _ in 0 ..< n {
                    let k = try readValue()
                    let v = try readValue()
                    out[k] = v
                }
                return .map(out)
            default:
                throw BurashkaInviteError.malformed
            }
        }
    }
}

