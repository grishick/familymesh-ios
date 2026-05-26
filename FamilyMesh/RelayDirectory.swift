import Foundation

/// Ordered relay URLs + roster merge — parity with `apps/desktop/src/main/relay-settings.ts`.
enum RelayDirectory {
    static func normalize(_ url: String) -> String {
        url.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func dedupeURLs(_ urls: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in urls {
            let n = normalize(raw)
            guard !n.isEmpty else { continue }
            let key = n.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            out.append(n)
        }
        return out
    }

    /// Split a multiline text field into normalized fallback URLs (Settings / Login).
    static func fallbackURLsFromMultiline(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { normalize(String($0)) }
            .filter { !$0.isEmpty }
    }

    /// Primary first, then fallbacks from a multiline string — used for Settings “try order” preview.
    static func orderedURLOrderForDisplay(primary: String, fallbackMultiline: String) -> [String] {
        buildOrdered(primary: primary, fallbacks: fallbackURLsFromMultiline(fallbackMultiline))
    }

    /// Primary first, then fallbacks, deduped.
    static func buildOrdered(primary: String, fallbacks: [String]) -> [String] {
        let p = normalize(primary)
        let rest = dedupeURLs(fallbacks).filter { $0.lowercased() != p.lowercased() }
        if p.isEmpty { return rest }
        return [p] + rest
    }

    /// Merge mesh roster with saved primary + fallback order — parity with
    /// `mergeUserRelayOrderWithServerRoster` in `relay-settings.ts` (not the legacy union merge).
    static func mergeRoster(
        primary: String,
        fallbacks: [String],
        roster: [RelayRosterEntry]
    ) -> (primary: String, fallbacks: [String]) {
        let serverUrls = dedupeURLs(roster.map { normalize($0.url) })
        if serverUrls.isEmpty {
            let p = normalize(primary)
            let rest = dedupeURLs(fallbacks).filter { $0.lowercased() != p.lowercased() }
            return (p, rest)
        }

        var serverLower: [String: String] = [:]
        for u in serverUrls {
            serverLower[u.lowercased()] = u
        }

        let userOrder = dedupeURLs([normalize(primary)] + fallbacks.map(normalize))
        var ordered: [String] = []
        var seen = Set<String>()
        for raw in userOrder {
            guard let canon = serverLower[raw.lowercased()] else { continue }
            let key = canon.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            ordered.append(canon)
        }
        for u in serverUrls {
            let key = u.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            ordered.append(u)
        }

        guard let first = ordered.first else {
            return (serverUrls[0], Array(serverUrls.dropFirst()))
        }
        return (first, Array(ordered.dropFirst()))
    }

    /// After a successful call to `usedBaseURL`, move it to primary if it was a fallback.
    static func fallbacksAfterPromoting(
        oldPrimary: String,
        newPrimary: String,
        previousFallbacks: [String]
    ) -> [String] {
        let norm = normalize(newPrimary)
        if normalize(oldPrimary).lowercased() == norm.lowercased() { return previousFallbacks }
        return dedupeURLs(previousFallbacks + [oldPrimary]).filter { $0.lowercased() != norm.lowercased() }
    }
}
