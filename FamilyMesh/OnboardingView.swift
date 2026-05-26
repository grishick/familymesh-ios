import PhotosUI
import SwiftUI

struct OnboardingView: View {
    @EnvironmentObject private var app: AppViewModel
    @Environment(\.locale) private var locale

    private func tr(_ key: String) -> String {
        key.localized(for: locale)
    }
    @State private var displayName = ""
    @State private var username = ""
    @State private var password = ""
    @State private var passwordConfirm = ""
    @State private var photosItem: PhotosPickerItem?
    @State private var avatarDataUrl: String?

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
                    Text(tr("onboard_title"))
                        .font(.system(.largeTitle, design: .serif).weight(.bold))
                        .foregroundStyle(MessengerTheme.headingText)

                    Text("version_line".localizedFormat(for: locale, AppVersion.fullLabel))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(MessengerTheme.secondaryText)

                    Text(
                        app.onboardingRequiresDevicePin
                            ? tr("onboard_body_pin")
                            : tr("onboard_body_no_pin")
                    )
                    .font(.subheadline)
                    .foregroundStyle(MessengerTheme.secondaryText)

                    VStack(alignment: .leading, spacing: 10) {
                        fieldLabel(tr("onboard_display_name"))
                        TextField("", text: $displayName)
                            .textFieldStyle(.plain)
                            .padding(14)
                            .background(MessengerTheme.cardFill)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(.white)
                            .textInputAutocapitalization(.words)

                        PhotosPicker(tr("onboard_choose_picture"), selection: $photosItem, matching: .images)
                            .foregroundStyle(MessengerTheme.accent)
                        if avatarDataUrl != nil {
                            Button(tr("onboard_clear_picture"), role: .destructive) { avatarDataUrl = nil }
                        }

                        onboardingPhotoPreview(avatarDataUrl: avatarDataUrl, displayName: displayName)

                        if app.onboardingRequiresDevicePin {
                            fieldLabel(tr("onboard_username_hint"))
                            TextField("", text: $username)
                                .textFieldStyle(.plain)
                                .padding(14)
                                .background(MessengerTheme.cardFill)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .foregroundStyle(.white)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .onChange(of: username) { _, new in
                                    username = new.lowercased()
                                }

                            PasswordFieldWithReveal(title: tr("onboard_password_local"), text: $password)

                            PasswordFieldWithReveal(title: tr("onboard_confirm_password"), text: $passwordConfirm)
                        }
                    }

                    if let banner = app.banner {
                        Text(banner)
                            .font(.footnote)
                            .foregroundStyle(.red.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button {
                        app.banner = nil
                        if app.onboardingRequiresDevicePin {
                            guard password == passwordConfirm else {
                                app.banner = tr("onboard_password_mismatch")
                                return
                            }
                            Task {
                                await app.completeOnboarding(
                                    displayName: displayName,
                                    avatarDataUrl: avatarDataUrl,
                                    username: username,
                                    password: password
                                )
                            }
                        } else {
                            Task {
                                await app.completePassphraseOnboarding(
                                    displayName: displayName,
                                    avatarDataUrl: avatarDataUrl
                                )
                            }
                        }
                    } label: {
                        Text(tr("continue"))
                            .font(.system(.headline, design: .serif))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MessengerTheme.accent)
                    .disabled(app.busy)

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
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(tr("onboard_relay_invite_toolbar")) {
                    Task { await app.retreatFromProfileOnboardingToLogin() }
                }
                .foregroundStyle(MessengerTheme.accent)
            }
        }
        .onChange(of: photosItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    avatarDataUrl = ProfileImageCodec.jpegDataUrlFromPickerData(data)
                }
                photosItem = nil
            }
        }
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(MessengerTheme.secondaryText)
    }

    @ViewBuilder
    private func onboardingPhotoPreview(avatarDataUrl: String?, displayName: String) -> some View {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let initial = trimmed.isEmpty ? "?" : String(trimmed.prefix(1)).uppercased()
        ZStack {
            if let url = avatarDataUrl, !url.isEmpty {
                DataUrlImageView(dataUrl: url)
                    .aspectRatio(1, contentMode: .fill)
                    .frame(width: 120, height: 120)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(MessengerTheme.accent.opacity(0.4), lineWidth: 2))
            } else {
                Circle()
                    .fill(MessengerTheme.cardFill)
                    .frame(width: 120, height: 120)
                    .overlay(
                        Text(initial)
                            .font(.title.weight(.semibold))
                            .foregroundStyle(MessengerTheme.secondaryText)
                    )
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
        .accessibilityLabel(avatarDataUrl == nil ? tr("onboard_photo_preview_none_ax") : tr("onboard_photo_preview_ax"))
    }
}

#Preview {
    NavigationStack {
        OnboardingView()
            .environmentObject(AppViewModel())
    }
}
