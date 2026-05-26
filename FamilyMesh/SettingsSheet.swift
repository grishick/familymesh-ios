import PhotosUI
import SwiftUI

/// Matches Android `SettingsDialog`: collapsible sections — General, Relay, Profile — or profile-only mode.
struct SettingsSheet: View {
    var profileOnly: Bool = false
    /// When `true`, expand Privacy & Threat Mode on first appear (e.g. opened from relay-min banner).
    var initialThreatExpanded: Bool = false
    /// When `true`, the sheet is shown as a top-level tab — hide the Done button.
    var asTab: Bool = false
    @EnvironmentObject private var app: AppViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    @AppStorage(AppLocaleStorage.key) private var localeTag: String = "en"
    @AppStorage(IncomingCallRingtone.userDefaultsKey) private var incomingRingtoneId: String = "classic"

    @State private var generalExpanded = false
    @State private var notificationsExpanded = false
    @State private var relayExpanded = false
    @State private var profileExpanded = false
    @State private var threatExpanded = false

    @State private var relayDraft: String = ""
    @State private var fallbackDraft: String = ""
    @State private var relayTimeoutDraft: String = ""
    @State private var relayRetryDraft: String = ""

    @State private var nameDraft: String = ""
    @State private var photosItem: PhotosPickerItem?
    @State private var avatarDraft: String?

    @State private var showResetDeviceConfirm = false

    /// Currently-pending Threat Mode in the Settings picker (nil ⇒ no pending change). When
    /// set to `.feral` we also collect the unlock + red codes inline.
    @State private var pendingThreatMode: ThreatMode?
    @State private var threatUnlock: String = ""
    @State private var threatUnlockConfirm: String = ""
    @State private var threatRed: String = ""
    @State private var threatRedConfirm: String = ""
    @State private var threatError: String?
    @State private var threatInfo: String?
    /// Bumped on each successful transition so the picker re-reads `ThreatModeSettings`.
    @State private var threatRefreshTick: Int = 0

    private func tr(_ key: String) -> String {
        key.localized(for: locale)
    }

    @ViewBuilder
    private var profileEditor: some View {
        profilePhotoPreview
        TextField(tr("display_name_placeholder"), text: $nameDraft)
        PhotosPicker(tr("choose_profile_photo"), selection: $photosItem, matching: .images)
        if avatarDraft != nil {
            Button(tr("clear_photo"), role: .destructive) { avatarDraft = nil }
        }
        Button(tr("save_profile")) {
            Task {
                await app.updateProfile(displayName: nameDraft, avatarDataUrl: avatarDraft)
            }
        }
        .disabled(nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        Text(tr("profile_footer"))
            .font(.caption2)
            .foregroundStyle(.tertiary)
    }

    var body: some View {
        NavigationStack {
            List {
                if profileOnly {
                    profileEditor
                } else {
                expandableSection(title: tr("settings_section_general"), expanded: $generalExpanded) {
                    Text("version_line".localizedFormat(for: locale, AppVersion.fullLabel))
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Picker(tr("settings_language"), selection: $localeTag) {
                        Text("language_english".localized(for: AppLocaleStorage.preferenceLocale(identifier: "en")))
                            .tag("en")
                        Text("language_russian".localized(for: AppLocaleStorage.preferenceLocale(identifier: "ru")))
                            .tag("ru")
                    }
                    .pickerStyle(.inline)

                    if let apnsErr = app.apnsRelayRegistrationError {
                        Text(apnsErr)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Button(tr("sign_out"), role: .destructive) {
                        app.signOut()
                        dismiss()
                    }
                    Button(tr("reset_device_outline")) {
                        showResetDeviceConfirm = true
                    }
                }

                expandableSection(title: tr("settings_section_notifications"), expanded: $notificationsExpanded) {
                    Picker(tr("incoming_call_ringtone_label"), selection: $incomingRingtoneId) {
                        ForEach(IncomingCallRingtone.allIds, id: \.self) { id in
                            Text(tr(IncomingCallRingtone.localizationKey(for: id))).tag(id)
                        }
                    }
                    .onChange(of: incomingRingtoneId) { _, _ in
                        FamilyMeshCallKitAdapter.shared.reloadRingtoneConfigurationIfIdle()
                    }
                }

                expandableSection(title: tr("settings_section_relay"), expanded: $relayExpanded) {
                    if !app.myFingerprintHex.isEmpty {
                        LabeledContent(tr("fingerprint_label"), value: app.myFingerprintHex)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }

                    TextField(tr("primary_relay_placeholder"), text: $relayDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField(tr("fallback_relays_placeholder"), text: $fallbackDraft, axis: .vertical)
                        .lineLimit(3 ... 8)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField(tr("relay_probe_timeout_placeholder"), text: $relayTimeoutDraft)
                        .keyboardType(.numberPad)
                    TextField(tr("relay_retries_placeholder"), text: $relayRetryDraft)
                        .keyboardType(.numberPad)
                    Button(tr("save_relay_urls")) {
                        app.relayURL = relayDraft
                        app.relayFallbackLines = fallbackDraft
                        app.relayProbeTimeoutSeconds =
                            Double(relayTimeoutDraft.trimmingCharacters(in: .whitespacesAndNewlines)) ?? app.relayProbeTimeoutSeconds
                        app.relayRetryCount =
                            Int(relayRetryDraft.trimmingCharacters(in: .whitespacesAndNewlines)) ?? app.relayRetryCount
                        app.saveRelayDraft()
                    }
                    Button(tr("test_relay")) {
                        app.relayURL = relayDraft
                        app.relayFallbackLines = fallbackDraft
                        app.relayProbeTimeoutSeconds =
                            Double(relayTimeoutDraft.trimmingCharacters(in: .whitespacesAndNewlines)) ?? app.relayProbeTimeoutSeconds
                        app.relayRetryCount =
                            Int(relayRetryDraft.trimmingCharacters(in: .whitespacesAndNewlines)) ?? app.relayRetryCount
                        app.saveRelayDraft()
                        Task { await app.testRelayHealth() }
                    }
                    Button(tr("relay_version")) {
                        app.relayURL = relayDraft
                        app.relayFallbackLines = fallbackDraft
                        app.relayProbeTimeoutSeconds =
                            Double(relayTimeoutDraft.trimmingCharacters(in: .whitespacesAndNewlines)) ?? app.relayProbeTimeoutSeconds
                        app.relayRetryCount =
                            Int(relayRetryDraft.trimmingCharacters(in: .whitespacesAndNewlines)) ?? app.relayRetryCount
                        app.saveRelayDraft()
                        Task { await app.fetchRelayVersion() }
                    }

                    if app.busy {
                        ProgressView()
                    }

                    if let banner = app.banner, !banner.isEmpty {
                        Text(banner)
                            .font(.footnote)
                            .foregroundStyle(.red.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let line = app.statusLine, !line.isEmpty {
                        Text(line)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(tr("relay_history_hint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button(tr("redownload_history")) {
                        Task { await app.restoreHistoryFromRelay() }
                    }
                    .disabled(app.busy)

                    Text(tr("relay_section_footer_fallbacks"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)

                    let order = RelayDirectory.orderedURLOrderForDisplay(primary: relayDraft, fallbackMultiline: fallbackDraft)
                    if order.isEmpty {
                        Text(tr("dash_placeholder")).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(order.enumerated()), id: \.offset) { _, url in
                            Text(url)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                    }

                    Text(tr("try_order_footer"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                expandableSection(title: tr("settings_section_threat_mode"), expanded: $threatExpanded) {
                    threatModePicker
                }

                expandableSection(title: tr("settings_section_profile"), expanded: $profileExpanded) {
                    profileEditor
                }
                }
            }
            .navigationTitle(profileOnly ? tr("settings_section_profile") : tr("settings_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !asTab {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(tr("done")) { dismiss() }
                    }
                }
            }
            .onAppear {
                relayDraft = app.relayURL
                fallbackDraft = app.relayFallbackLines
                relayTimeoutDraft = String(Int(app.relayProbeTimeoutSeconds))
                relayRetryDraft = String(app.relayRetryCount)
                nameDraft = app.profileDisplayName
                avatarDraft = app.profileAvatar
                if initialThreatExpanded {
                    threatExpanded = true
                }
            }
            .onChange(of: app.relayURL) { _, v in
                relayDraft = v
            }
            .onChange(of: app.relayFallbackLines) { _, v in
                fallbackDraft = v
            }
            .onChange(of: app.relayProbeTimeoutSeconds) { _, v in
                relayTimeoutDraft = String(Int(v))
            }
            .onChange(of: app.relayRetryCount) { _, v in
                relayRetryDraft = String(v)
            }
            .onChange(of: app.profileDisplayName) { _, v in
                nameDraft = v
            }
            .onChange(of: app.profileAvatar) { _, v in
                avatarDraft = v
            }
            .onChange(of: photosItem) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        if let url = ProfileImageCodec.jpegDataUrlFromPickerData(data) {
                            avatarDraft = url
                        }
                    }
                    photosItem = nil
                }
            }
            .alert(tr("reset_device_settings_title"), isPresented: $showResetDeviceConfirm) {
                Button(tr("cancel"), role: .cancel) {}
                Button(tr("reset_device"), role: .destructive) {
                    app.clearLocalData()
                    dismiss()
                }
            } message: {
                Text(tr("reset_device_settings_body"))
            }
        }
    }

    /// Interactive "Privacy & Threat Mode" picker — six-way transitions clamped to the
    /// relay's last-known minimum. Mirrors the Android `ThreatModePicker` and the iOS
    /// counterpart of `docs/PLAN_THREAT_MODE_ENCRYPTED_STORAGE.md` "Threat Mode setting".
    @ViewBuilder
    private var threatModePicker: some View {
        // `threatRefreshTick` keeps the view dependent on local state so the SwiftUI runtime
        // re-reads the singleton after a transition (`ThreatModeSettings` is not @Published).
        let _ = threatRefreshTick
        let current = ThreatModeSettings.shared.mode
        let relayMin = ThreatModeSettings.shared.lastKnownRelayMin
        let target = pendingThreatMode ?? current

        Text(tr("threat_mode_picker_heading"))
            .font(.subheadline.weight(.semibold))
        Text("\(tr("threat_mode_current_label")) \(tr(threatModeLabelKey(current)))")
            .font(.caption)
            .foregroundStyle(.secondary)
        if relayMin != .housecat {
            Text("\(tr("threat_mode_required_by_relay")) \(tr(threatModeLabelKey(relayMin)))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        ForEach([ThreatMode.housecat, .indoorOutdoor, .feral], id: \.rank) { mode in
            let allowed = mode.rank >= relayMin.rank
            Button {
                pendingThreatMode = mode
                threatError = nil
                threatInfo = nil
                if mode != .feral {
                    threatUnlock = ""
                    threatUnlockConfirm = ""
                    threatRed = ""
                    threatRedConfirm = ""
                }
            } label: {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: target == mode ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(allowed ? MessengerTheme.accent : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tr(threatModeLabelKey(mode)))
                            .font(.body)
                            .foregroundStyle(allowed ? .primary : .secondary)
                        Text(tr(threatModeDescriptionKey(mode)))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.plain)
            .disabled(!allowed || app.threatTransitionBusy)
        }

        if target == .feral && target != current {
            SecureField(tr("feral_unlock_code_label"), text: $threatUnlock)
                .textContentType(.oneTimeCode)
                .keyboardType(.numberPad)
            SecureField(tr("feral_unlock_code_confirm_label"), text: $threatUnlockConfirm)
                .textContentType(.oneTimeCode)
                .keyboardType(.numberPad)
            SecureField(tr("feral_red_code_label"), text: $threatRed)
                .textContentType(.oneTimeCode)
                .keyboardType(.numberPad)
            SecureField(tr("feral_red_code_confirm_label"), text: $threatRedConfirm)
                .textContentType(.oneTimeCode)
                .keyboardType(.numberPad)
        }

        if let err = threatError {
            Text(err)
                .font(.caption)
                .foregroundStyle(.red)
        }
        if let info = threatInfo {
            Text(info)
                .font(.caption)
                .foregroundStyle(.green)
        }

        if target != current {
            Text(tr("threat_mode_apply_warning"))
                .font(.caption2)
                .foregroundStyle(.orange)
            Button {
                Task { await applyPendingThreatMode() }
            } label: {
                if app.threatTransitionBusy && app.threatTransitionTarget == target {
                    ProgressView()
                } else {
                    Text(tr("threat_mode_apply"))
                }
            }
            .disabled(app.threatTransitionBusy)
            if app.threatTransitionBusy && app.threatTransitionTarget == target {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(app.threatTransitionStatus ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if app.threatTransitionBusy, app.threatTransitionTarget != nil {
                // Showing a transition to a DIFFERENT mode than the one currently selected in the picker.
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(tr("threat_mode_progress_active_elsewhere"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        Text(tr("threat_mode_explainer"))
            .font(.caption2)
            .foregroundStyle(.tertiary)
    }

    private func applyPendingThreatMode() async {
        guard let target = pendingThreatMode else { return }
        threatError = nil
        threatInfo = nil
        if target == .feral {
            guard threatUnlock == threatUnlockConfirm, threatRed == threatRedConfirm else {
                threatError = tr("feral_err_codes_mismatch")
                return
            }
            guard threatUnlock != threatRed else {
                threatError = tr("feral_err_same_codes")
                return
            }
        }
        let result = await app.transitionThreatMode(
            target: target,
            unlock: target == .feral ? threatUnlock : nil,
            red: target == .feral ? threatRed : nil
        )
        switch result {
        case .ok:
            threatInfo = tr("threat_mode_apply_done")
            pendingThreatMode = nil
            threatUnlock = ""
            threatUnlockConfirm = ""
            threatRed = ""
            threatRedConfirm = ""
            threatRefreshTick &+= 1
        case .error(let msg):
            threatError = msg
        }
    }

    private func threatModeDescriptionKey(_ mode: ThreatMode) -> String {
        switch mode {
        case .housecat: return "threat_mode_desc_housecat"
        case .indoorOutdoor: return "threat_mode_desc_indoor_outdoor"
        case .feral: return "threat_mode_desc_feral"
        }
    }

    private func threatModeLabelKey(_ mode: ThreatMode) -> String {
        switch mode {
        case .housecat: return "threat_mode_current_housecat"
        case .indoorOutdoor: return "threat_mode_current_indoor_outdoor"
        case .feral: return "threat_mode_current_feral"
        }
    }

    private var profilePhotoPreview: some View {
        let trimmed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let initial = trimmed.isEmpty ? "?" : String(trimmed.prefix(1)).uppercased()
        return HStack {
            Spacer(minLength: 0)
            ZStack {
                if let url = avatarDraft, !url.isEmpty {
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
                        .overlay(Circle().stroke(MessengerTheme.accent.opacity(0.25), lineWidth: 2))
                }
            }
            Spacer(minLength: 0)
        }
        .listRowBackground(Color.clear)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            (avatarDraft ?? "").isEmpty
                ? tr("onboard_photo_preview_none_ax")
                : tr("onboard_photo_preview_ax")
        )
    }

    @ViewBuilder
    private func expandableSection<Content: View>(
        title: String,
        expanded: Binding<Bool>,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Section {
            Button {
                expanded.wrappedValue.toggle()
            } label: {
                HStack {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: expanded.wrappedValue ? "chevron.up" : "chevron.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            if expanded.wrappedValue {
                content()
            }
        }
    }
}
