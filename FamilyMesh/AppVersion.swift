import Foundation

enum AppVersion {
    static var marketing: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }

    /// Shown on welcome / login (parity with Android `VERSION_NAME (VERSION_CODE)`).
    static var fullLabel: String {
        "\(marketing) (\(build))"
    }
}
