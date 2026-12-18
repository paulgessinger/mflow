import MFlowCore
import SwiftUI

/// One pill per emoji under a message. Tapping one adds or removes the user's own reaction.
struct ReactionPills: View {
    let post: MMPost
    let store: ChatStore
    let toggle: (_ name: String, _ add: Bool) -> Void
    @Environment(EmojiStore.self) private var emoji: EmojiStore?

    var body: some View {
        let groups = Dictionary(grouping: post.reactions, by: \.emojiName)
        ForEach(groups.keys.sorted(), id: \.self) { name in
            let reactions = groups[name] ?? []
            let selected = reactions.contains { $0.userID == store.user?.id }
            let names = reactions.map { reaction in
                (store.users[reaction.userID] ?? store.inbox.authors[reaction.userID])?.displayName
                    ?? "Member " + String(reaction.userID.prefix(6))
            }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            Button { toggle(name, !selected) } label: {
                HStack(spacing: 3) {
                    if let symbol = EmojiSearch.unicode(for: name) { Text(verbatim: symbol) }
                    else if let artwork = emoji?.artwork(named: name) {
                        EmojiImage(artwork: artwork).frame(width: 14, height: 14)
                    }
                    else { Text(verbatim: ":\(name):") }
                    Text(reactions.count, format: .number)
                }.font(.caption.weight(.medium)).padding(.horizontal, 7)
                    .modifier(ReactionPillSize())
            }.buttonStyle(.plain)
                .accessibilityLabel(":\(name):, \(reactions.count) reactions")
                .modifier(ReactionPillAppearance(selected: selected))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityHint(selected ? "Remove your reaction" : "Add your reaction")
                .help(([":\(name):"] + names).joined(separator: "\n"))
        }
    }
}

extension MMPost {
    /// The spelling to toggle for a quick reaction, and whether it is already the user's.
    /// Mattermost accepts aliases such as +1 and thumbsup, so keep the one already on the post.
    func quickReaction(_ name: String, userID: String?) -> (name: String, mine: Bool) {
        let glyph = EmojiSearch.unicode(for: name)
        let existing = reactions.filter { $0.emojiName == name || (glyph != nil && EmojiSearch.unicode(for: $0.emojiName) == glyph) }
        let mine = existing.first { $0.userID == userID }
        return (mine?.emojiName ?? existing.first?.emojiName ?? name, mine != nil)
    }
}

struct ReactionPillSize: ViewModifier {
    // A finger needs a taller target than a pointer.
    #if os(macOS)
    @ScaledMetric(relativeTo: .caption) private var height: CGFloat = 20
    #else
    @ScaledMetric(relativeTo: .caption) private var height: CGFloat = 28
    #endif

    func body(content: Content) -> some View {
        content.frame(height: height).contentShape(Capsule())
    }
}

struct ReactionPillAppearance: ViewModifier {
    let selected: Bool
    @State private var hovered = false

    func body(content: Content) -> some View {
        let tint: Color = selected ? .accentColor : .secondary
        let opacity = selected ? 0.18 : 0.12
        content
            .background(tint.opacity(hovered ? opacity * 2 : opacity), in: Capsule())
            .overlay {
                if selected {
                    Capsule().strokeBorder(Color.accentColor, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Capsule())
            #if os(macOS)
            .onTranscriptHover(duringScroll: false) { hovered = $0 }
            .pointerStyle(hovered ? .link : .default)
            #endif
    }
}
