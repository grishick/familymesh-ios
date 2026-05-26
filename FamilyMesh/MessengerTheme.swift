import SwiftUI

/// Jazz Age art deco palette — smoky plum lounges, etched brass trims, parchment text.
enum MessengerTheme {
    static let backgroundTop = Color(red: 0.21, green: 0.12, blue: 0.175)
    static let backgroundBottom = Color(red: 0.055, green: 0.03, blue: 0.055)
    static let cardFill = Color.white.opacity(0.07)
    /// Brass — buttons, hairlines, trims
    static let accent = Color(red: 0.835, green: 0.685, blue: 0.215)
    static let secondaryText = Color(red: 0.93, green: 0.88, blue: 0.82).opacity(0.62)
    /// Large titles on plum backgrounds — warm paper contrast
    static let headingText = Color(red: 0.985, green: 0.96, blue: 0.905)
    static let listRowHighlight = Color.white.opacity(0.09)
}

extension View {
    /// Slim brass-lit rule along the safe area top edge (hotel marquee vibe).
    func messengerArtDecoTopHairline() -> some View {
        overlay(alignment: .top) {
            LinearGradient(
                colors: [
                    MessengerTheme.accent.opacity(0.78),
                    MessengerTheme.accent.opacity(0.12),
                    MessengerTheme.accent.opacity(0.35),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(height: 3)
            .ignoresSafeArea(edges: .top)
        }
    }

    /// Card & panel framing — etched brass inset line on smoky glass.
    func messengerArtDecoCard(cornerRadius: CGFloat, style: RoundedCornerStyle = .continuous)
        -> some View
    {
        background(MessengerTheme.cardFill)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: style))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: style)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                MessengerTheme.accent.opacity(0.88),
                                MessengerTheme.accent.opacity(0.28),
                                MessengerTheme.accent.opacity(0.55),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1.5
                    )
            )
    }
}
