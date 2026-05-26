import Foundation
import LiveKit

enum LiveKitSDKReachability {
    static func probe(
        livekitUrl: String,
        participantToken: String,
        iceServersJSON: Data?,
        timeoutSeconds: TimeInterval = 6
    ) async -> Bool {
        let url = livekitUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = participantToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, !token.isEmpty else { return false }

        let timeout = max(2, min(12, timeoutSeconds))
        let room = Room()
        let options = ConnectOptions(
            autoSubscribe: false,
            reconnectAttempts: 0,
            socketConnectTimeoutInterval: timeout,
            primaryTransportConnectTimeout: timeout,
            publisherTransportConnectTimeout: timeout,
            iceServers: iceServers(from: iceServersJSON),
            enableMicrophone: false
        )

        do {
            try await room.connect(url: url, token: token, connectOptions: options)
            await room.disconnect()
            return true
        } catch {
            await room.disconnect()
            return false
        }
    }

    private static func iceServers(from data: Data?) -> [IceServer] {
        guard let data, !data.isEmpty,
              let raw = try? JSONSerialization.jsonObject(with: data)
        else { return [] }

        let objects: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            objects = arr
        } else if let obj = raw as? [String: Any] {
            objects = [obj]
        } else {
            objects = []
        }

        var out: [IceServer] = []
        for obj in objects {
            let urlsVal = obj["urls"]
            let urls: [String] =
                switch urlsVal {
                case let s as String: [s]
                case let a as [String]: a
                default: []
                }
            guard !urls.isEmpty else { continue }
            let username = obj["username"] as? String
            let credential = obj["credential"] as? String
            out.append(IceServer(urls: urls, username: username, credential: credential))
        }
        return out
    }
}
