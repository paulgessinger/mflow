import QuickLook
import SwiftUI

/// Presents the attachment store's Quick Look file from UIKit.
/// SwiftUI's quickLookPreview wraps Quick Look in a white sheet that flashed before an image's black view.
struct QuickLookPresenter: UIViewControllerRepresentable {
    let store: AttachmentStore

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        guard let url = store.quickLookURL, context.coordinator.url != url, host.presentedViewController == nil else { return }
        context.coordinator.url = url
        let preview = QLPreviewController()
        preview.dataSource = context.coordinator
        preview.delegate = context.coordinator
        host.present(preview, animated: true)
    }

    func makeCoordinator() -> Coordinator { Coordinator(store: store) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource, @preconcurrency QLPreviewControllerDelegate {
        let store: AttachmentStore
        var url: URL?

        init(store: AttachmentStore) { self.store = store }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { url == nil ? 0 : 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            (url ?? URL(filePath: "/")) as NSURL
        }

        func previewControllerDidDismiss(_ controller: QLPreviewController) {
            url = nil
            store.quickLookURL = nil
        }
    }
}
