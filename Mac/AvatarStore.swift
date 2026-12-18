#if os(macOS)
import AppKit
#else
import UIKit
#endif
import ImageIO
import MFlowCore
import SwiftUI

private actor AvatarDecoder {
    func cachedImage(at file: URL) -> CGImage? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return image(data)
    }

    func image(_ data: Data, caching file: URL? = nil) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 128
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        if let file {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        return thumbnail
    }
}

/// Observe each image separately so a newly loaded avatar updates only its own rows.
@MainActor @Observable
private final class AvatarEntry {
    var image: CGImage?
    @ObservationIgnored var requested = false
    @ObservationIgnored var retryAfter = Date.distantPast
}

@MainActor @Observable
final class AvatarStore {
    @ObservationIgnored private var entries: [String: AvatarEntry] = [:]
    private var client: MattermostClient?
    private let decoder = AvatarDecoder()
    /// Known upload timestamps let us reuse a versioned disk cache across sessions.
    @ObservationIgnored var knownUser: (String) -> MMUser? = { _ in nil }
    @ObservationIgnored var serverDirectory: String?
    @ObservationIgnored private let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appending(path: "MFlow/avatars", directoryHint: .isDirectory)

    func configure(client: MattermostClient?) {
        guard self.client !== client else { return }
        entries.removeAll()
        self.client = client
    }

    private func entry(for key: String) -> AvatarEntry {
        if let existing = entries[key] { return existing }
        let entry = AvatarEntry()
        entries[key] = entry
        return entry
    }

    func userImage(_ id: String) -> CGImage? {
        guard !id.isEmpty, let client else { return nil }
        let version = knownUser(id)?.pictureVersion ?? 0
        let key = "u-\(id)-\(version)"
        let entry = entry(for: key)
        if let image = entry.image { return image }
        guard !entry.requested, entry.retryAfter <= .now else { return nil }
        entry.requested = true
        Task {
            defer { entry.requested = false }
            let root = serverDirectory.flatMap { directory?.appending(component: $0) } ?? directory
            let file = version > 0 ? root?.appending(component: key) : nil
            if let file, let cached = await decoder.cachedImage(at: file) { entry.image = cached; return }
            guard self.client === client else { return }
            if let data = try? await client.profileImage(userID: id), self.client === client,
               let image = await decoder.image(data, caching: file) { entry.image = image }
            else { entry.retryAfter = .now.addingTimeInterval(15) }
        }
        return nil
    }

    func teamImage(_ id: String) -> CGImage? {
        guard !id.isEmpty, let client else { return nil }
        let entry = entry(for: "t-" + id)
        if let image = entry.image { return image }
        guard !entry.requested else { return nil }
        entry.requested = true
        Task {
            if let data = try? await client.teamIcon(teamID: id), self.client === client {
                entry.image = await decoder.image(data)
            }
        }
        return nil
    }
}

struct WorkspaceAvatar: View {
    let name: String
    let id: String
    let size: CGFloat
    /// The person whose picture to show. Leave nil for a group or a system author.
    var user: String? = nil
    @Environment(AvatarStore.self) private var avatars: AvatarStore?

    #if os(macOS)
    @Environment(\.profileStore) private var profileStore

    var body: some View {
        picture.overlay {
            if let user, !user.isEmpty, profileStore != nil {
                let rect = CGRect(x: 0, y: 0, width: size, height: size)
                LinkTracking(regions: [.init(url: MessageReference.author(user).url, rect: rect)], mode: .avatar)
                    .frame(width: size, height: size)
            }
        }
    }
    #else
    var body: some View { picture }
    #endif

    @ViewBuilder private var picture: some View {
        if let user, let image = avatars?.userImage(user) {
            Image(decorative: image, scale: 1).resizable().interpolation(.high).scaledToFill()
                .frame(width: size, height: size).clipShape(Circle())
                .accessibilityHidden(true)
        } else {
            let colors: [Color] = [.teal, .purple, .indigo, .blue, .pink, .brown]
            let tint = colors[id.utf8.reduce(0) { ($0 + Int($1)) % colors.count }]
            let words = name.split(whereSeparator: { $0.isWhitespace || $0 == "," })
            let initials = words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
            Text(verbatim: initials.isEmpty ? "?" : initials)
                .font(.system(size: size * 0.37, weight: .semibold, design: .rounded))
                .foregroundStyle(.white).frame(width: size, height: size).background(tint, in: Circle())
                .accessibilityHidden(true)
        }
    }
}

/// A team's own icon, or a tinted tile with its initials when it has none.
struct TeamIcon: View {
    let team: WorkspaceTeam
    let size: CGFloat
    @Environment(AvatarStore.self) private var avatars: AvatarStore?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.28)
        if let image = avatars?.teamImage(team.id) {
            Image(decorative: image, scale: 1).resizable().interpolation(.high).scaledToFill()
                .frame(width: size, height: size).clipShape(shape)
                .accessibilityHidden(true)
        } else {
            let colors: [Color] = [.teal, .blue, .purple, .orange, .green, .pink, .indigo, .brown]
            let tint = colors[team.id.utf8.reduce(0) { ($0 + Int($1)) % colors.count }]
            let words = team.name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            let initials = words.count > 1 ? words.prefix(2).compactMap(\.first).map(String.init).joined() : String(team.name.prefix(2))
            Text(verbatim: initials.uppercased())
                .font(.system(size: size * 0.38, weight: .bold, design: .rounded))
                .foregroundStyle(.white).frame(width: size, height: size).background(tint.gradient, in: shape)
                .accessibilityHidden(true)
        }
    }
}
