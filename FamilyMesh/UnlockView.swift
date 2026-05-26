import SwiftUI

struct UnlockView: View {
    @EnvironmentObject private var app: AppViewModel
    @Environment(\.locale) private var locale

    private func tr(_ key: String) -> String {
        key.localized(for: locale)
    }
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [MessengerTheme.backgroundTop, MessengerTheme.backgroundBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(tr("unlock_screen_title"))
                        .font(.system(.largeTitle, design: .serif).weight(.bold))
                        .foregroundStyle(MessengerTheme.headingText)

                    Text("version_line".localizedFormat(for: locale, AppVersion.fullLabel))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(MessengerTheme.secondaryText)

                    Text(tr("unlock_hint_body"))
                    .font(.subheadline)
                    .foregroundStyle(MessengerTheme.secondaryText)

                    VStack(alignment: .leading, spacing: 10) {
                        fieldLabel(tr("unlock_username"))
                        TextField("", text: $username)
                            .textFieldStyle(.plain)
                            .padding(14)
                            .background(MessengerTheme.cardFill)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(.white)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        PasswordFieldWithReveal(title: tr("unlock_password_title"), text: $password)
                    }

                    if let banner = app.banner {
                        Text(banner)
                            .font(.footnote)
                            .foregroundStyle(.red.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button {
                        app.banner = nil
                        Task { await app.verifyUnlock(username: username, password: password) }
                    } label: {
                        Text(tr("unlock_action"))
                            .font(.system(.headline, design: .serif))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MessengerTheme.accent)
                    .disabled(app.busy)

                    Button {
                        app.signOut()
                    } label: {
                        Text(tr("unlock_sign_out"))
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white.opacity(0.85))

                    if app.busy {
                        ProgressView()
                            .tint(MessengerTheme.accent)
                    }

                    Spacer(minLength: 40)
                }
                .padding(24)
            }
        }
        .messengerArtDecoTopHairline()
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(MessengerTheme.secondaryText)
    }
}

#Preview {
    UnlockView()
        .environmentObject(AppViewModel())
}
