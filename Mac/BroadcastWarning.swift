#if os(macOS)
import AppKit
#else
import UIKit
#endif
import MFlowCore

#if os(iOS)
/// A Cancel-or-act alert over whatever is on screen, for store code with no view to attach it to.
@MainActor enum Confirmation {
    static func ask(_ title: String, message: String, action: String) async -> Bool {
        let window = UIApplication.shared.connectedScenes.lazy.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        guard var top = window?.rootViewController else { return false }
        while let presented = top.presentedViewController { top = presented }
        return await withCheckedContinuation { done in
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done.resume(returning: false) })
            alert.addAction(UIAlertAction(title: action, style: .default) { _ in done.resume(returning: true) })
            top.present(alert, animated: true)
        }
    }
}
#endif

struct BroadcastCancelled: LocalizedError {
    var errorDescription: String? { "Channel mention cancelled." }
}

struct BroadcastWarning {
    let mention: String
    let members: Int?
    let zones: Int?

    private static let tokens = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}._@/])@(channel|all|here)(?![\p{L}\p{N}_-]|\.[\p{L}\p{N}_])"#,
        options: .caseInsensitive)

    static func mention(in text: String) -> String? {
        guard text.contains("@") else { return nil }
        var visible = text
        if let markdown = try? AttributedString(markdown: text) {
            visible = markdown.runs.map { run in
                let codeBlock = run.presentationIntent?.components.contains {
                    if case .codeBlock = $0.kind { return true }
                    return false
                } ?? false
                if codeBlock || run.inlinePresentationIntent?.contains(.code) == true || run.link != nil { return " " }
                return String(markdown[run.range].characters)
            }.joined(separator: " ")
        }
        var here: String?
        for match in tokens.matches(in: visible, range: NSRange(visible.startIndex..., in: visible)) {
            guard let range = Range(match.range, in: visible) else { continue }
            let name = visible[range].lowercased()
            if name != "@here" { return name }
            here = name
        }
        return here
    }

    init?(mention: String, members: Int?, timeZones: [String]?) {
        if let members, members <= 5 { return nil }
        self.mention = mention
        self.members = members
        let count = Set((timeZones ?? []).filter { !$0.isEmpty }).count
        zones = count > 0 ? count : nil
    }

    var message: String {
        let audience = mention == "@here" ? "online members" : "everyone"
        let size = members.map { "\($0) members" } ?? "an unknown number of members"
        let spread = zones.map { " across \($0) time zone" + ($0 == 1 ? "" : "s") } ?? ""
        return "\(mention) may notify \(audience) in this channel. The channel has \(size)\(spread)."
    }

    @MainActor static func present(_ warning: BroadcastWarning, in channel: MMChannel) async -> Bool {
        let title = "Send \(warning.mention) to \(channel.workspaceTitle)?"
        #if os(iOS)
        return await Confirmation.ask(title, message: warning.message, action: "Send")
        #else
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = warning.message
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        alert.addButton(withTitle: "Send").keyEquivalent = ""
        return alert.runModal() == .alertSecondButtonReturn
        #endif
    }
}

extension ChatStore {
    func confirmBroadcast(_ mention: String, in channel: MMChannel, client: MattermostClient) async throws {
        let offline = isOffline
        async let members: Int? = offline ? nil : try? await client.memberCount(in: channel.id)
        async let zones: [String]? = offline ? nil : try? await client.channelTimeZones(in: channel.id)
        let warning = await BroadcastWarning(mention: mention, members: members, timeZones: zones)
        try Task.checkCancellation()
        guard self.client === client else { throw CancellationError() }
        guard let warning else { return }
        guard await presentBroadcastWarning(warning, channel) else { throw BroadcastCancelled() }
    }
}
