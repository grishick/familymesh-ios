import Foundation

enum LiveKitReachability {
    static func probeURL(livekitUrl: String, participantToken: String, sdk: String = "familymesh-ios-probe") -> URL? {
        guard var components = URLComponents(string: livekitUrl.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == "ws" || components.scheme == "wss"
        else { return nil }
        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmedPath.isEmpty {
            components.path = "/rtc"
        } else if !trimmedPath.hasSuffix("/rtc") && trimmedPath != "rtc" {
            components.path = "/" + trimmedPath + "/rtc"
        }
        var queryItems = components.queryItems ?? []
        queryItems.append(URLQueryItem(name: "auto_subscribe", value: "1"))
        queryItems.append(URLQueryItem(name: "sdk", value: sdk))
        queryItems.append(URLQueryItem(name: "version", value: "0"))
        queryItems.append(URLQueryItem(name: "protocol", value: "16"))
        components.queryItems = queryItems
        return components.url
    }

    static func probeRequest(livekitUrl: String, participantToken: String, sdk: String = "familymesh-ios-probe") -> URLRequest? {
        guard let url = probeURL(livekitUrl: livekitUrl, participantToken: participantToken, sdk: sdk) else {
            return nil
        }
        var request = URLRequest(url: url)
        request.addValue("Bearer \(participantToken)", forHTTPHeaderField: "Authorization")
        return request
    }

    static func shouldSubmitTelemetry(
        now: TimeInterval,
        lastSubmittedAt: TimeInterval,
        minInterval: TimeInterval,
        force: Bool = false
    ) -> Bool {
        if force { return true }
        return now.isFinite && now - lastSubmittedAt >= minInterval
    }
}
