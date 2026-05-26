import Foundation

/// User-selected UI language (`en` | `ru`) — bundles both localizations with the app.
enum AppLocaleStorage {
    static let key = "familymesh_locale"

    static func preferenceLocale(identifier tag: String) -> Locale {
        tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("ru")
            ? Locale(identifier: "ru")
            : Locale(identifier: "en")
    }
}

extension Bundle {
    /// Resolves strings from `en.lproj` or `ru.lproj`, not system language.
    static func familyMeshStrings(locale: Locale) -> Bundle {
        let id = locale.identifier.lowercased()
        let code = id.hasPrefix("ru") ? "ru" : "en"
        if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
           let bundle = Bundle(path: path)
        {
            return bundle
        }
        return .main
    }
}

extension String {
    func localized(for locale: Locale) -> String {
        NSLocalizedString(self, bundle: .familyMeshStrings(locale: locale), comment: "")
    }

    func localizedFormat(for locale: Locale, _ args: CVarArg...) -> String {
        let format = localized(for: locale)
        return withVaList(args) {
            NSString(format: format, locale: locale, arguments: $0) as String
        }
    }
}
