import SwiftUI
import UIKit

/// Renders a `data:image/...;base64,...` string (e.g. profile / picker previews).
struct DataUrlImageView: View {
    let dataUrl: String
    /// `true` for circular avatars (crop); `false` for in-chat attachments (preserve aspect).
    var useFill: Bool = true

    var body: some View {
        Group {
            if dataUrl.hasPrefix("data:"),
               let idx = dataUrl.firstIndex(of: ",")
            {
                let payload = String(dataUrl[dataUrl.index(after: idx)...]).filter { !$0.isWhitespace }
                if let data = Data(base64Encoded: payload, options: [.ignoreUnknownCharacters]),
                   let ui = UIImage(data: data)
                {
                    Image(uiImage: ui)
                        .resizable()
                        .aspectRatio(contentMode: useFill ? .fill : .fit)
                } else {
                    Image(systemName: "photo")
                        .foregroundStyle(MessengerTheme.secondaryText)
                }
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(MessengerTheme.secondaryText)
            }
        }
    }
}
