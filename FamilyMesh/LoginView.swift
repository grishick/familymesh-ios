import SwiftUI
import UIKit
import PhotosUI
import AVFoundation

struct LoginView: View {
    @EnvironmentObject private var app: AppViewModel
    @Environment(\.locale) private var locale

    private func tr(_ key: String) -> String {
        key.localized(for: locale)
    }
    @FocusState private var focusedField: Field?
    @State private var burashkaPickerItem: PhotosPickerItem?
    @State private var showQrScanner = false
    @State private var entryMode: EntryMode = .pick

    private enum Field {
        case confirmPhrase
        case restorePhrase
    }

    private enum EntryMode {
        case pick
        case join
        case have
    }

    private enum JoinStep {
        case addInvite
        case passphrase
        case redeem
    }

    private enum PhraseMode {
        case pick
        case createShow
        case createConfirm
        case restore
    }

    @State private var phraseMode: PhraseMode = .pick
    @State private var generated = ""
    @State private var confirmText = ""
    @State private var restoreText = ""
    /// Same-device passphrase entry when keys already exist (e.g. after sign-out); mirrors Android login.
    @State private var inlineReturnPhrase = ""
    @State private var joinStep: JoinStep = .addInvite

    private var hasIdentity: Bool {
        !app.myFingerprintHex.isEmpty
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
                VStack(alignment: .leading, spacing: 20) {
                    VStack(spacing: 12) {
                        Text(tr("login_welcome_title"))
                            .font(.system(.largeTitle, design: .serif).weight(.bold))
                            .foregroundStyle(MessengerTheme.headingText)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)

                        if entryMode == .pick {
                            Text("version_line".localizedFormat(for: locale, AppVersion.fullLabel))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(MessengerTheme.secondaryText)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity)

                    if app.pendingRelayProfileSetup {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(tr("login_finish_profile"))
                                .font(.system(.headline, design: .serif))
                                .foregroundStyle(MessengerTheme.headingText)
                            Text(tr("login_finish_profile_body"))
                            .font(.system(.subheadline, design: .serif))
                            .foregroundStyle(MessengerTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)

                            Button {
                                app.openRelayProfileOnboarding()
                            } label: {
                                Text(tr("login_continue_profile_setup"))
                                    .font(.system(.headline, design: .serif))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(MessengerTheme.accent)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .messengerArtDecoCard(cornerRadius: 14, style: .continuous)
                    }

                    if entryMode == .pick {
                        VStack(spacing: 12) {
                            Button { entryMode = .join } label: {
                                Text(tr("login_join_invite"))
                                    .font(.system(.headline, design: .serif))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(MessengerTheme.accent)

                            Button {
                                app.inviteCode = ""
                                entryMode = .have
                                phraseMode = .restore
                            } label: {
                                Text(tr("login_have_account"))
                                    .font(.system(.headline, design: .serif))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                            }
                            .buttonStyle(.bordered)
                            .tint(MessengerTheme.accent)
                        }
                    }

                    if entryMode == .join {
                        if joinStep == .addInvite {
                            sectionTitle(tr("login_join_section"))
                            inviteQrPickRow

                            Button {
                                if hasIdentity {
                                    joinStep = .redeem
                                } else {
                                    joinStep = .passphrase
                                    phraseMode = .pick
                                    generated = ""
                                    confirmText = ""
                                    restoreText = ""
                                }
                            } label: {
                                Text(tr("continue"))
                                    .font(.system(.headline, design: .serif))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(MessengerTheme.accent)
                            .disabled(
                                app.busy || app.inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            )

                            Button {
                                entryMode = .pick
                                app.banner = nil
                                app.statusLine = nil
                                joinStep = .addInvite
                            } label: {
                                Text(tr("back"))
                                    .font(.system(.headline, design: .serif))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                            }
                            .buttonStyle(.bordered)
                            .tint(MessengerTheme.accent)
                            .disabled(app.busy)
                        } else if joinStep == .passphrase {
                            sectionTitle(tr("login_secret_passphrase"))
                            phraseBlock(allowRestore: false)

                            // Only at the passphrase "hub" (.pick): offer Back to add-invite.
                            // createShow / createConfirm already include Back to the previous phrase step;
                            // showing both produced two identical Back buttons.
                            if phraseMode == .pick {
                                Button {
                                    // Let the user rescan / load a different invite.
                                    app.banner = nil
                                    app.statusLine = nil
                                    joinStep = .addInvite
                                } label: {
                                    Text(tr("back"))
                                        .font(.system(.headline, design: .serif))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 14)
                                }
                                .buttonStyle(.bordered)
                                .tint(MessengerTheme.accent)
                                .disabled(app.busy)
                            }
                        } else if joinStep == .redeem {
                            sectionTitle(tr("login_join_section"))
                            Button {
                                app.saveRelayDraft()
                                Task { await app.redeemInvite() }
                            } label: {
                                Text(tr("continue"))
                                    .font(.system(.headline, design: .serif))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(MessengerTheme.accent)
                            .disabled(
                                app.busy || !hasIdentity
                                    || app.inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            )

                            Button {
                                // Allow going back to rescan / edit relay list if redeem fails.
                                app.banner = nil
                                app.statusLine = nil
                                joinStep = .addInvite
                            } label: {
                                Text(tr("back"))
                                    .font(.system(.headline, design: .serif))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                            }
                            .buttonStyle(.bordered)
                            .tint(MessengerTheme.accent)
                            .disabled(app.busy)
                        }
                    } else if entryMode == .have {
                        sectionTitle(tr("login_secret_passphrase"))
                        if app.promptForInviteQr {
                            let uploadTitle = "login_upload_qr_code".localized(for: locale)
                            Text(tr("login_relay_missing_hint"))
                                .font(.system(.subheadline, design: .serif))
                                .foregroundStyle(MessengerTheme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)

                            Button {
                                app.promptForInviteQr = false
                                app.banner = nil
                                app.statusLine = nil
                                inlineReturnPhrase = ""
                                restoreText = ""
                            } label: {
                                Text(tr("login_enter_passphrase"))
                                    .font(.system(.headline, design: .serif))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                            }
                            .buttonStyle(.bordered)
                            .tint(MessengerTheme.accent)
                            .disabled(app.busy)

                            HStack(spacing: 12) {
                                PhotosPicker(selection: $burashkaPickerItem, matching: .images) {
                                    SymbolButtonLabel(title: uploadTitle, systemImage: "photo")
                                }
                                .buttonStyle(.bordered)
                                .tint(MessengerTheme.accent)
                                .disabled(app.busy)

                                Button { showQrScanner = true } label: {
                                    SymbolButtonLabel(title: tr("login_scan_qr_code"), systemImage: "camera")
                                }
                                .buttonStyle(.bordered)
                                .tint(MessengerTheme.accent)
                                .disabled(app.busy)
                            }
                        } else
                        if hasIdentity {
                            Text(tr("login_device_fingerprint"))
                                .font(.caption.monospaced())
                                .foregroundStyle(MessengerTheme.secondaryText)
                                .textSelection(.enabled)
                                .padding(.vertical, 2)

                            Text(tr("login_returning_device_hint"))
                            .font(.system(.subheadline, design: .serif))
                            .foregroundStyle(MessengerTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)

                            TextField(tr("phrase_word_placeholder"), text: $inlineReturnPhrase, axis: .vertical)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .textContentType(.none)
                                .lineLimit(4 ... 8)
                                .padding(12)
                                .background(Color.white.opacity(0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .foregroundStyle(.white)

                            Button {
                                Task { await app.applyRecoveryPhrase(inlineReturnPhrase) }
                            } label: {
                                Text(tr("login_unlock_passphrase"))
                                    .font(.system(.headline, design: .serif))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(MessengerTheme.accent)
                            .disabled(app.busy || inlineReturnPhrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            PhotosPicker(selection: $burashkaPickerItem, matching: .images) {
                                SymbolButtonLabel(title: tr("login_upload_qr_code"), systemImage: "photo")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.bordered)
                            .tint(MessengerTheme.accent)
                            .disabled(app.busy)

                            Button { showQrScanner = true } label: {
                                SymbolButtonLabel(title: tr("login_scan_qr_code"), systemImage: "camera")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.bordered)
                            .tint(MessengerTheme.accent)
                            .disabled(app.busy)
                        } else {
                            VStack(alignment: .leading, spacing: 12) {
                                TextField(tr("phrase_word_placeholder"), text: $restoreText, axis: .vertical)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .textContentType(.none)
                                    .lineLimit(4 ... 8)
                                    .padding(12)
                                    .background(Color.white.opacity(0.08))
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                    .foregroundStyle(.white)
                                    .focused($focusedField, equals: .restorePhrase)

                                Button {
                                    Task { await app.applyRecoveryPhrase(restoreText) }
                                } label: {
                                    Text(tr("continue"))
                                        .font(.system(.headline, design: .serif))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 14)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(MessengerTheme.accent)
                                .disabled(app.busy || restoreText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                                PhotosPicker(selection: $burashkaPickerItem, matching: .images) {
                                    SymbolButtonLabel(title: tr("login_upload_qr_code"), systemImage: "photo")
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 6)
                                }
                                .buttonStyle(.bordered)
                                .tint(MessengerTheme.accent)
                                .disabled(app.busy)

                                Button { showQrScanner = true } label: {
                                    SymbolButtonLabel(title: tr("login_scan_qr_code"), systemImage: "camera")
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 6)
                                }
                                .buttonStyle(.bordered)
                                .tint(MessengerTheme.accent)
                                .disabled(app.busy)

                                Button {
                                    entryMode = .pick
                                    app.banner = nil
                                    app.statusLine = nil
                                    restoreText = ""
                                    inlineReturnPhrase = ""
                                    phraseMode = .pick
                                } label: {
                                    Text(tr("back"))
                                        .font(.system(.headline, design: .serif))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 14)
                                }
                                .buttonStyle(.bordered)
                                .tint(MessengerTheme.accent)
                                .disabled(app.busy)
                            }
                        }
                    }

                    if let banner = app.banner {
                        Text(banner)
                            .font(.footnote)
                            .foregroundStyle(.red.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let line = app.statusLine {
                        Text(line)
                            .font(.caption.monospaced())
                            .foregroundStyle(MessengerTheme.secondaryText)
                            .textSelection(.enabled)
                    }

                    if app.busy {
                        ProgressView()
                            .tint(MessengerTheme.accent)
                            .padding(.top, 4)
                    }

                    Spacer(minLength: 40)
                }
                .padding(24)
            }
        }
        .messengerArtDecoTopHairline()
        .onChange(of: app.myFingerprintHex) { _, newVal in
            if !newVal.isEmpty {
                // In join-with-invite, we immediately redeem and transition away; avoid flashing
                // the passphrase picker again after confirming.
                if entryMode == .join,
                   !app.inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    return
                }
                phraseMode = .pick
                generated = ""
                confirmText = ""
                restoreText = ""
                inlineReturnPhrase = ""
            }
        }
        .onChange(of: burashkaPickerItem) { _, item in
            guard let item else { return }
            let loc = locale
            Task {
                defer { burashkaPickerItem = nil }
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let img = UIImage(data: data),
                      let ci = CIImage(image: img)
                else {
                    app.banner = "burashka_read_failed".localized(for: loc)
                    return
                }
                let det = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
                let feats = det?.features(in: ci) ?? []
                let msg = (feats.first as? CIQRCodeFeature)?.messageString
                guard let msg, !msg.isEmpty else {
                    app.banner = "burashka_no_qr".localized(for: loc)
                    return
                }
                if app.promptForInviteQr {
                    await app.loadBurashkaInviteFromQrTextAndResume(msg)
                } else {
                    await app.loadBurashkaInviteFromQrText(msg)
                    if !app.inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        joinStep = hasIdentity ? .redeem : .passphrase
                    }
                }
            }
        }
        .sheet(isPresented: $showQrScanner) {
            QrScannerSheet { text in
                showQrScanner = false
                guard let text, !text.isEmpty else { return }
                Task {
                    if app.promptForInviteQr {
                        await app.loadBurashkaInviteFromQrTextAndResume(text)
                    } else {
                        await app.loadBurashkaInviteFromQrText(text)
                        if !app.inviteCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            joinStep = hasIdentity ? .redeem : .passphrase
                        }
                    }
                }
            }
        }
    }

    @MainActor
    private func sectionTitle(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption.weight(.semibold))
            .foregroundStyle(MessengerTheme.secondaryText)
            .padding(.top, 4)
    }

    @ViewBuilder
    private func phraseBlock(allowRestore: Bool) -> some View {
        Text(tr("phrase_six_words_intro"))
        .font(.system(.subheadline, design: .serif))
        .foregroundStyle(MessengerTheme.secondaryText)

        switch phraseMode {
        case .pick:
            phrasePick(allowRestore: allowRestore)
        case .createShow:
            phraseCreateShow
        case .createConfirm:
            phraseCreateConfirm
        case .restore:
            if allowRestore {
                phraseRestore
            } else {
                phrasePick(allowRestore: allowRestore)
            }
        }
    }

    private func phrasePick(allowRestore: Bool) -> some View {
        VStack(spacing: 12) {
            Button {
                do {
                    generated = try app.randomRecoveryPhrase()
                    phraseMode = .createShow
                } catch {
                    app.banner = error.localizedDescription
                }
            } label: {
                Text(tr("login_create_passphrase"))
                    .font(.system(.headline, design: .serif))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(MessengerTheme.accent)
            .disabled(app.busy)

            if allowRestore {
                Button {
                    phraseMode = .restore
                } label: {
                    Text(tr("login_restore_passphrase"))
                        .font(.system(.headline, design: .serif))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.bordered)
                .tint(MessengerTheme.accent)
                .disabled(app.busy)
            }
        }
    }

    private var phraseCreateShow: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("phrase_write_down_instructions"))
                .foregroundStyle(MessengerTheme.secondaryText)
            Text(generated)
                .font(.body.monospaced())
                .foregroundStyle(.white)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .textSelection(.enabled)

            Button {
                UIPasteboard.general.string = generated
            } label: {
                Label(tr("copy_passphrase"), systemImage: "doc.on.doc")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.bordered)
            .tint(MessengerTheme.accent)

            Button {
                confirmText = ""
                phraseMode = .createConfirm
            } label: {
                Text(tr("phrase_wrote_down_continue"))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(MessengerTheme.accent)

            Button {
                phraseMode = .pick
            } label: {
                Text(tr("back"))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.bordered)
            .tint(MessengerTheme.accent)
        }
    }

    private var phraseCreateConfirm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("phrase_confirm_hint"))
                .foregroundStyle(MessengerTheme.secondaryText)
            TextField(tr("phrase_word_placeholder"), text: $confirmText, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textContentType(.none)
                .lineLimit(4 ... 8)
                .padding(12)
                .background(Color.white.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(.white)
                .focused($focusedField, equals: .confirmPhrase)

            if let banner = app.banner {
                Text(banner)
                    .font(.footnote)
                    .foregroundStyle(.red.opacity(0.9))
            }

            Button {
                let a = MnemonicDerivation.normalize(generated)
                let b = MnemonicDerivation.normalize(confirmText)
                if a != b {
                    app.banner = tr("passphrase_mismatch_banner")
                    return
                }
                Task { await app.applyRecoveryPhrase(generated, redeemLoadedInviteIfPresent: true) }
            } label: {
                Text(tr("confirm_and_continue"))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(MessengerTheme.accent)
            .disabled(app.busy)

            Button {
                phraseMode = .createShow
            } label: {
                Text(tr("back"))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.bordered)
            .tint(MessengerTheme.accent)
        }
    }

    private var phraseRestore: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("phrase_restore_instructions"))
            .foregroundStyle(MessengerTheme.secondaryText)
            TextField(tr("phrase_word_placeholder"), text: $restoreText, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textContentType(.none)
                .lineLimit(4 ... 8)
                .padding(12)
                .background(Color.white.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(.white)
                .focused($focusedField, equals: .restorePhrase)

            if let banner = app.banner {
                Text(banner)
                    .font(.footnote)
                    .foregroundStyle(.red.opacity(0.9))
            }

            Button {
                Task { await app.applyRecoveryPhrase(restoreText) }
            } label: {
                Text(tr("login_unlock_passphrase"))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(MessengerTheme.accent)
            .disabled(app.busy)

            Button {
                restoreText = ""
                phraseMode = .pick
            } label: {
                Text(tr("back"))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.bordered)
            .tint(MessengerTheme.accent)
        }
    }

    @ViewBuilder
    private func labeledField(
        title: String,
        text: Binding<String>,
        field: Field,
        keyboard: UIKeyboardType,
        autocap: TextInputAutocapitalization
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(MessengerTheme.secondaryText)
            TextField("", text: text)
                .textFieldStyle(.plain)
                .padding(14)
                .background(MessengerTheme.cardFill)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .foregroundStyle(.white)
                .focused($focusedField, equals: field)
                .keyboardType(keyboard)
                .textInputAutocapitalization(autocap)
                .autocorrectionDisabled()
        }
    }

    @ViewBuilder
    private var inviteQrPickRow: some View {
        let uploadTitle = "login_upload_qr_code".localized(for: locale)
        let scanTitle = "login_scan_qr_code".localized(for: locale)
        HStack(spacing: 12) {
            PhotosPicker(selection: $burashkaPickerItem, matching: .images) {
                SymbolButtonLabel(title: uploadTitle, systemImage: "photo")
            }
            .buttonStyle(.bordered)
            .tint(MessengerTheme.accent)
            .disabled(app.busy)

            Button {
                showQrScanner = true
            } label: {
                SymbolButtonLabel(title: scanTitle, systemImage: "camera")
            }
            .buttonStyle(.bordered)
            .tint(MessengerTheme.accent)
            .disabled(app.busy)
        }
    }
}

private struct SymbolButtonLabel: View {
    let title: String
    let systemImage: String

    var body: some View {
        HStack {
            Image(systemName: systemImage)
            Text(title)
                .font(.system(.headline, design: .serif))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
    }
}

private struct QrScannerSheet: UIViewControllerRepresentable {
    let onResult: (String?) -> Void

    func makeUIViewController(context: Context) -> UIViewController {
        QrScannerViewController(onResult: onResult)
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}

/// NSObject delegate avoids `UIViewController` + `AVCaptureMetadataOutputObjectsDelegate` main-actor conformance issues;
/// keep callbacks on the main queue (set below) for UI / SwiftUI sheet dismissal.
private final class QrMetadataOutputDelegate: NSObject, AVCaptureMetadataOutputObjectsDelegate {
    private let onQrPayload: (String) -> Void
    weak var session: AVCaptureSession?

    init(onQrPayload: @escaping (String) -> Void) {
        self.onQrPayload = onQrPayload
        super.init()
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              obj.type == .qr,
              let s = obj.stringValue,
              !s.isEmpty
        else { return }
        session?.stopRunning()
        onQrPayload(s)
    }
}

private final class QrScannerViewController: UIViewController {
    private let session = AVCaptureSession()
    private let onResult: (String?) -> Void
    private var metadataDelegate: QrMetadataOutputDelegate?
    private var previewLayer: AVCaptureVideoPreviewLayer?

    init(onResult: @escaping (String?) -> Void) {
        self.onResult = onResult
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device)
        else {
            onResult(nil)
            return
        }
        if session.canAddInput(input) { session.addInput(input) }

        let output = AVCaptureMetadataOutput()
        if session.canAddOutput(output) { session.addOutput(output) }

        let delegate = QrMetadataOutputDelegate { [weak self] text in
            self?.onResult(text)
        }
        delegate.session = session
        metadataDelegate = delegate
        output.setMetadataObjectsDelegate(delegate, queue: .main)
        output.metadataObjectTypes = [.qr]

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.layer.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !session.isRunning { session.startRunning() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if session.isRunning { session.stopRunning() }
    }
}

#Preview {
    NavigationStack {
        LoginView()
            .environmentObject(AppViewModel())
    }
}
