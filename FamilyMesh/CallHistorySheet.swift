import SwiftUI

/// Localized list of past calls. Tapping a row dismisses the sheet and dials the same channel/media
/// via [AppViewModel.redialFromCallLog].
struct CallHistorySheet: View {
    /// When `true`, the sheet is shown as a top-level tab — hide the close button.
    var asTab: Bool = false
    @EnvironmentObject var app: AppViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var systemLocale

    private var locale: Locale {
        AppLocaleStorage.preferenceLocale(
            identifier: UserDefaults.standard.string(forKey: AppLocaleStorage.key) ?? systemLocale.identifier
        )
    }

    private func tr(_ key: String) -> String {
        key.localized(for: locale)
    }

    var body: some View {
        NavigationStack {
            Group {
                if app.callLog.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "phone")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(MessengerTheme.secondaryText)
                        Text(tr("call_history_empty"))
                            .font(.body)
                            .foregroundStyle(MessengerTheme.secondaryText)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(app.callLog) { entry in
                            Button {
                                Task {
                                    if !asTab { dismiss() }
                                    await app.redialFromCallLog(entry)
                                }
                            } label: {
                                CallHistoryRow(entry: entry, locale: locale)
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Color.clear)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                LinearGradient(
                    colors: [MessengerTheme.backgroundTop, MessengerTheme.backgroundBottom],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .navigationTitle(tr("call_history_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !asTab {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(tr("call_history_close")) { dismiss() }
                    }
                }
            }
        }
    }
}

private struct CallHistoryRow: View {
    let entry: CallLogEntry
    let locale: Locale
    @EnvironmentObject var app: AppViewModel

    private func tr(_ key: String) -> String {
        key.localized(for: locale)
    }

    private var isGroup: Bool { !entry.channelId.hasPrefix("dm:") }

    private var avatarFp: String? {
        if isGroup { return nil }
        let fp = String(entry.channelId.dropFirst(3))
        return fp.isEmpty ? entry.peerFingerprint : fp
    }

    private var title: String {
        if isGroup {
            let ch = app.channels.first(where: { $0.id == entry.channelId })
            let n = ch?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return n.isEmpty ? tr("group") : n
        }
        let fp = String(entry.channelId.dropFirst(3))
        let lookup = (app.peerNames[fp] ?? app.peerNames[entry.peerFingerprint] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return lookup.isEmpty ? tr("contact_fallback") : lookup
    }

    private var directionText: String {
        if entry.missed { return tr("call_direction_missed") }
        if entry.direction == "in" { return tr("call_direction_incoming") }
        return tr("call_direction_outgoing")
    }

    private var directionIcon: String {
        if entry.missed { return "arrow.down.left" }
        if entry.direction == "in" { return "arrow.down.left" }
        return "arrow.up.right"
    }

    private var directionColor: Color {
        if entry.missed { return .red }
        if entry.direction == "in" { return .blue }
        return .green
    }

    private var timestampText: String {
        let date = Date(timeIntervalSince1970: TimeInterval(entry.startedAtMs) / 1000.0)
        var cal = Calendar.current
        cal.timeZone = .current
        cal.locale = locale
        let f = DateFormatter()
        f.locale = locale
        f.timeZone = .current
        if cal.isDateInToday(date) {
            f.timeStyle = .short
            f.dateStyle = .none
            return f.string(from: date)
        }
        f.timeStyle = .short
        f.dateStyle = .short
        return f.string(from: date)
    }

    private var durationText: String? {
        guard let ended = entry.endedAtMs else { return nil }
        if entry.missed { return nil }
        let dMs = max(0, ended - entry.startedAtMs)
        if dMs <= 0 { return nil }
        let totalSec = Int(dMs / 1000)
        if totalSec < 60 {
            return String(format: tr("call_duration_seconds_fmt"), totalSec)
        }
        let minutes = totalSec / 60
        return String(format: tr("call_duration_minutes_fmt"), minutes)
    }

    var body: some View {
        HStack(spacing: 12) {
            if let fp = avatarFp, let dataUrl = app.peerAvatars[fp], !dataUrl.isEmpty {
                DataUrlImageView(dataUrl: dataUrl)
                    .frame(width: 40, height: 40)
                    .clipShape(Circle())
            } else {
                ZStack {
                    Circle().fill(Color.accentColor.opacity(0.18))
                    Text(String(title.prefix(1)).uppercased())
                        .font(.headline)
                        .foregroundStyle(.primary)
                }
                .frame(width: 40, height: 40)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(entry.missed ? Color.red : Color.primary)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Image(systemName: directionIcon)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(directionColor)
                    Text(directionText)
                        .font(.caption)
                        .foregroundStyle(directionColor)
                    if let durationText {
                        Text("(\(durationText))")
                            .font(.caption)
                            .foregroundStyle(MessengerTheme.secondaryText)
                    }
                    Text("· \(timestampText)")
                        .font(.caption)
                        .foregroundStyle(MessengerTheme.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}
