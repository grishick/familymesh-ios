import SwiftUI

/// Local PIN / onboarding password with a show/hide affordance (matches Android & desktop).
struct PasswordFieldWithReveal: View {
    let title: String
    @Binding var text: String
    @State private var revealed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(MessengerTheme.secondaryText)
            HStack(spacing: 10) {
                Group {
                    if revealed {
                        TextField("", text: $text)
                    } else {
                        SecureField("", text: $text)
                    }
                }
                .textFieldStyle(.plain)
                .foregroundStyle(.white)

                Button {
                    revealed.toggle()
                } label: {
                    // Slashed eye = concealed; open eye = visible (matches Android & desktop).
                    Image(systemName: revealed ? "eye.fill" : "eye.slash.fill")
                        .font(.body.weight(.medium))
                        .foregroundStyle(MessengerTheme.secondaryText)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(revealed ? "Hide password" : "Show password")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(MessengerTheme.cardFill)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}
