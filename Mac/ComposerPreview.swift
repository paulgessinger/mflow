import SwiftUI

/// The draft as it will look once sent.
struct ComposerPreview: View {
    let text: String
    /// The editor's text inset, so the preview starts where the text did.
    var inset: CGFloat = 3
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            ChannelMarkdown(text: ComposerToken.finishingSmiley(in: text))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, inset)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(160, max(16 + 2 * inset, contentHeight)))
    }
}
