import MFlowCore
import SwiftUI

extension EnvironmentValues {
    @Entry var messageEdit: ComposerMessageEdit? = nil
}

/// Each transcript owns its edit buffer; the regular draft can still change in another window.
@MainActor @Observable final class ComposerMessageEdit {
    private(set) var post: MMPost?
    var text = ""
    private(set) var saving = false
    private(set) var error: String?

    var canSave: Bool {
        guard let post, !saving else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !post.files.isEmpty || !post.fileIDs.isEmpty
    }
    func begin(_ post: MMPost) {
        guard self.post == nil else { return }
        self.post = post
        text = post.message
        error = nil
    }
    func cancel() {
        guard !saving else { return }
        post = nil
        text = ""
        error = nil
    }
    func save(in store: ChatStore) async {
        guard let post, canSave, post.userID == store.user?.id else { return }
        saving = true
        do {
            try await store.editMessage(text, postID: post.id)
            saving = false
            cancel()
        } catch {
            saving = false
            self.error = error.localizedDescription
        }
    }
}
