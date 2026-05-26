import SwiftUI
import UIKit

@MainActor
private func messengerApplyArtDecoNavigationChrome() {
    let nav = UINavigationBar.appearance()

    func serifVariant(of ui: UIFont) -> UIFont {
        guard let designed = ui.fontDescriptor.withDesign(.serif) else {
            return ui
        }
        return UIFont(descriptor: designed, size: ui.pointSize)
    }

    let headline = serifVariant(of: UIFont.preferredFont(forTextStyle: .headline))
    nav.titleTextAttributes = [
        .font: headline,
        .foregroundColor: UIColor(MessengerTheme.headingText),
    ]

    let large = serifVariant(of: UIFont.preferredFont(forTextStyle: .largeTitle))
    nav.largeTitleTextAttributes = [
        .font: large,
        .foregroundColor: UIColor(MessengerTheme.headingText),
    ]

    nav.tintColor = UIColor(MessengerTheme.accent)
}

@main
struct FamilyMeshApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var appModel = AppViewModel()
    @AppStorage(AppLocaleStorage.key) private var localeTag: String = "en"

    init() {
        if Thread.isMainThread {
            messengerApplyArtDecoNavigationChrome()
        } else {
            DispatchQueue.main.sync {
                messengerApplyArtDecoNavigationChrome()
            }
        }
    }

    private var appLocale: Locale {
        AppLocaleStorage.preferenceLocale(identifier: localeTag)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(\.locale, appLocale)
                .environmentObject(appModel)
                .preferredColorScheme(.dark)
        }
    }
}
