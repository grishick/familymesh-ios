import SwiftUI

/// Compact 4–10-digit secure entry used by both feral views.
private struct FeralCodeField: View {
    let title: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(MessengerTheme.secondaryText)
            SecureField("", text: $text)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .padding(14)
                .background(MessengerTheme.cardFill)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .foregroundStyle(.white)
                .onChange(of: text) { _, newValue in
                    let trimmed = String(newValue.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }.prefix(10))
                    if trimmed != newValue { text = trimmed }
                }
        }
    }
}

private func validFeralDigits(_ s: String) -> Bool {
    s.range(of: "^[0-9]{4,10}$", options: .regularExpression) != nil
}

/// Shown when the relay's `minThreatMode == feral` and we're below it after redeem/resume.
struct FeralRelaySignupView: View {
    @EnvironmentObject private var app: AppViewModel
    @Environment(\.locale) private var locale

    @State private var unlock = ""
    @State private var unlockConfirm = ""
    @State private var red = ""
    @State private var redConfirm = ""

    private func tr(_ key: String) -> String { key.localized(for: locale) }

    private var canSubmit: Bool {
        validFeralDigits(unlock)
            && unlock == unlockConfirm
            && validFeralDigits(red)
            && red == redConfirm
            && unlock != red
            && !app.busy
    }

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
                    Text(tr("feral_signup_title"))
                        .font(.system(.largeTitle, design: .serif).weight(.bold))
                        .foregroundStyle(MessengerTheme.headingText)
                    Text(tr("feral_signup_body"))
                        .font(.subheadline)
                        .foregroundStyle(MessengerTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    if let err = app.feralPinError {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.red.opacity(0.9))
                    }

                    FeralCodeField(title: tr("feral_unlock_code"), text: $unlock)
                    FeralCodeField(title: tr("feral_unlock_code_confirm"), text: $unlockConfirm)
                    FeralCodeField(title: tr("feral_red_code"), text: $red)
                    FeralCodeField(title: tr("feral_red_code_confirm"), text: $redConfirm)

                    Button {
                        app.clearFeralPinError()
                        Task {
                            await app.submitFeralRelaySignup(
                                unlock: unlock,
                                unlockConfirm: unlockConfirm,
                                red: red,
                                redConfirm: redConfirm
                            )
                        }
                    } label: {
                        Text(tr("feral_signup_continue"))
                            .font(.system(.headline, design: .serif))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MessengerTheme.accent)
                    .disabled(!canSubmit)

                    if app.busy {
                        ProgressView()
                            .tint(MessengerTheme.accent)
                            .frame(maxWidth: .infinity)
                    }

                    Spacer(minLength: 40)
                }
                .padding(24)
            }
        }
        .messengerArtDecoTopHairline()
    }
}

/// Shown on cold start (and after backgrounding) when feral mode is active and locked.
struct FeralPinView: View {
    @EnvironmentObject private var app: AppViewModel
    @Environment(\.locale) private var locale

    @State private var code = ""

    private func tr(_ key: String) -> String { key.localized(for: locale) }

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
                    Text(tr("feral_pin_title"))
                        .font(.system(.largeTitle, design: .serif).weight(.bold))
                        .foregroundStyle(MessengerTheme.headingText)
                    Text(tr("feral_pin_body"))
                        .font(.subheadline)
                        .foregroundStyle(MessengerTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    if app.feralPendingPushSurface == .message {
                        Text(tr("feral_pin_push_message_banner"))
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(MessengerTheme.accent)
                    } else if let inv = app.incomingCallInviteBanner {
                        let fp = inv.senderFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
                        let fromPeer = app.peerNames[fp]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let display: String = {
                            if !fromPeer.isEmpty { return fromPeer }
                            if fp.count > 10 { return String(fp.prefix(10)) + "…" }
                            return fp.isEmpty ? tr("contact_fallback") : fp
                        }()
                        Text(String(format: tr("feral_incoming_call_from"), display))
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(MessengerTheme.accent)
                    } else if app.feralPendingPushSurface == .call {
                        Text(tr("feral_incoming_call_label"))
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(MessengerTheme.accent)
                    }

                    if let err = app.feralPinError {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.red.opacity(0.9))
                    }

                    FeralCodeField(title: tr("feral_unlock_code"), text: $code)

                    Button {
                        app.clearFeralPinError()
                        let snapshot = code
                        code = ""
                        Task { await app.submitFeralPin(snapshot) }
                    } label: {
                        Text(tr("feral_pin_submit"))
                            .font(.system(.headline, design: .serif))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MessengerTheme.accent)
                    .disabled(app.busy || !validFeralDigits(code))

                    if app.busy {
                        ProgressView().tint(MessengerTheme.accent).frame(maxWidth: .infinity)
                    }

                    Spacer(minLength: 40)
                }
                .padding(24)
            }
        }
        .messengerArtDecoTopHairline()
    }
}
