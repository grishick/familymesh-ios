import Foundation

/// Matches desktop `decodeKeyBase64` / Android `decodeBase64KeyMaterial`.
enum Base64KeyMaterial {
    static func decode(_ raw: String) throws -> Data {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw Base64KeyMaterialError.empty }
        if s.contains("-") || s.contains("_") {
            s = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        }
        while s.count % 4 != 0 { s += "=" }
        guard let data = Data(base64Encoded: s) else { throw Base64KeyMaterialError.invalid }
        return data
    }
}

enum Base64KeyMaterialError: Error {
    case empty
    case invalid
}
